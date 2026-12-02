// Wave 2F tests (1 December 2026), appended to src/devices/src/virtio/block/worker.rs of libkrun
// 715c1c98 with the 15 patches of 2026-11-30-vsock-soak-and-patches, then run with and without each
// fix. Each test states one property of the bytes the write hook is given; a variant passes or
// fails it.
#[cfg(test)]
mod wave2_poc {
    use super::*;
    use crate::virtio::block::device::{BlockChangeAnswer, BlockChangeKind, BlockWriteHook};
    use crate::virtio::descriptor_utils::{DescriptorType, create_descriptor_chain};
    use imago::{DynStorage, FormatAccess, Storage, StorageOpenOptions, file::File, raw::Raw};
    use std::os::unix::fs::FileExt;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{Arc, RwLock};
    use utils::tempfile::TempFile;
    use vm_memory::{Address, Bytes, GuestMemoryBackend};

    struct Capture {
        written: Mutex<Vec<(u64, Vec<u8>)>>,
        largest: AtomicUsize,
    }

    impl BlockWriteHook for Capture {
        fn before_write(&self, _k: BlockChangeKind, _o: u64, _l: u64) -> io::Result<BlockChangeAnswer> {
            Ok(BlockChangeAnswer::ProceedAndReport)
        }
        fn written(&self, offset: u64, data: &[u8]) {
            self.largest.fetch_max(data.len(), Ordering::Relaxed);
            self.written.lock().unwrap().push((offset, data.to_vec()));
        }
    }

    impl Capture {
        fn new() -> Arc<Capture> {
            Arc::new(Capture { written: Mutex::new(Vec::new()), largest: AtomicUsize::new(0) })
        }
        /// The bytes the hook was given for one request, joined in offset order.
        fn take(&self) -> Vec<u8> {
            let mut w = std::mem::take(&mut *self.written.lock().unwrap());
            w.sort_by_key(|(o, _)| *o);
            w.into_iter().flat_map(|(_, d)| d).collect()
        }
    }

    fn disk(bytes: u64, hook: Arc<Capture>) -> (TempFile, Arc<DiskProperties>) {
        let backing = TempFile::new().unwrap();
        backing.as_file().set_len(bytes).unwrap();
        let file = File::open(StorageOpenOptions::new().write(true).filename(backing.as_path().to_str().unwrap())).unwrap();
        let raw = Raw::<Box<dyn DynStorage>>::open_image(Box::new(file), true).unwrap();
        let d = DiskProperties::new(Arc::new(RwLock::new(FormatAccess::new(raw))), Vec::new(), CacheType::Unsafe)
            .unwrap()
            .with_write_hook(Some(hook));
        (backing, Arc::new(d))
    }

    fn status_writer(mem: &GuestMemoryMmap, at: u64) -> Writer<'_> {
        let chain = create_descriptor_chain(mem, GuestAddress(at), GuestAddress(at + 0x1000), vec![(DescriptorType::Writable, 1)], 0).unwrap();
        Writer::new(mem, chain).unwrap()
    }

    /// One write request of `len` bytes from guest address 0x1010 to sector 0.
    fn write_once(mem: &GuestMemoryMmap, d: &DiskProperties, len: usize) {
        let head = create_descriptor_chain(mem, GuestAddress(0), GuestAddress(0x1000),
            vec![(DescriptorType::Readable, 16), (DescriptorType::Readable, len as u32)], 0).unwrap();
        mem.write_obj(RequestHeader { request_type: VIRTIO_BLK_T_OUT, sector: 0, ..Default::default() }, GuestAddress(0x1000)).unwrap();
        let mut reader = Reader::new(mem, head).unwrap();
        let header: RequestHeader = reader.read_obj().unwrap();
        let mut w = status_writer(mem, 0x30000);
        BlockWorker::process_request(header, &mut reader, &mut w, d).unwrap();
    }

    /// A guest vCPU rewrites the request's buffer while the device writes it. Property: the hook's
    /// bytes are the bytes on the disk after the request.
    #[test]
    fn w2_hook_bytes_are_on_disk_while_the_guest_rewrites_its_buffer() {
        const LEN: usize = 64 * 1024;
        let mem = GuestMemoryMmap::from_ranges(&[(GuestAddress(0), 0x40000)]).unwrap();
        let hook = Capture::new();
        let (backing, d) = disk(1 << 20, hook.clone());
        let host = mem.get_host_address(GuestAddress(0x1010)).unwrap() as usize;
        let stop = Arc::new(AtomicBool::new(false));
        let s2 = stop.clone();
        let vcpu = std::thread::spawn(move || {
            let mut v = 0u8;
            while !s2.load(Ordering::Relaxed) {
                v = v.wrapping_add(1);
                unsafe { std::ptr::write_bytes(host as *mut u8, v, LEN) };
            }
        });
        let (mut bad, trials) = (0, 300);
        for _ in 0..trials {
            write_once(&mem, &d, LEN);
            let mut on_disk = vec![0u8; LEN];
            backing.as_file().read_exact_at(&mut on_disk, 0).unwrap();
            if hook.take() != on_disk {
                bad += 1;
            }
        }
        stop.store(true, Ordering::Relaxed);
        vcpu.join().unwrap();
        println!("W2 double fetch: {bad} of {trials} writes gave the hook bytes that are not on the disk");
        assert_eq!(bad, 0);
    }

    /// Another writer of the same image (a second queue's worker, were libkrun to process requests
    /// in parallel, or any host code writing the file) writes the same sectors while the device
    /// writes them. The guest's buffer does not change. Property: the hook's bytes are the bytes
    /// this request wrote.
    #[test]
    fn w2_hook_bytes_are_the_requests_with_a_second_writer() {
        const LEN: usize = 64 * 1024;
        let mem = GuestMemoryMmap::from_ranges(&[(GuestAddress(0), 0x40000)]).unwrap();
        let hook = Capture::new();
        let (_backing, d) = disk(1 << 20, hook.clone());
        let stop = Arc::new(AtomicBool::new(false));
        let (s2, d2) = (stop.clone(), d.clone());
        let other = std::thread::spawn(move || {
            let x = vec![0xEEu8; LEN];
            while !s2.load(Ordering::Relaxed) {
                // Through the same lock and the same image as the worker's own writes.
                d2.file.write().unwrap().write(&x[..], 0).unwrap();
            }
        });
        let (mut bad, trials) = (0, 300);
        for i in 0..trials {
            let pattern = vec![(i % 200) as u8 + 1; LEN];
            mem.write_slice(&pattern, GuestAddress(0x1010)).unwrap();
            write_once(&mem, &d, LEN);
            if hook.take() != pattern {
                bad += 1;
            }
        }
        stop.store(true, Ordering::Relaxed);
        other.join().unwrap();
        println!("W2 second writer: {bad} of {trials} writes gave the hook bytes another write put there");
        assert_eq!(bad, 0);
    }

    /// 128 descriptors of 512 KiB all naming the same guest pages (64 MiB in all, 1 MiB of guest
    /// RAM). Property: no host buffer for the hook is larger than 1 MiB.
    #[test]
    fn w2_hook_buffer_is_bounded_with_aliased_descriptors() {
        const GUEST_RAM: u64 = 1 << 20;
        const SEG: u32 = 512 * 1024;
        const NSEG: u16 = 128;
        let mem = GuestMemoryMmap::from_ranges(&[(GuestAddress(0), GUEST_RAM as usize)]).unwrap();
        let hook = Capture::new();
        let (_backing, d) = disk(256 << 20, hook.clone());
        let desc = |i: u16, addr: u64, len: u32, flags: u16| {
            let at = GuestAddress(u64::from(i) * 16);
            mem.write_obj(addr, at).unwrap();
            mem.write_obj(len, at.unchecked_add(8u64)).unwrap();
            mem.write_obj(flags, at.unchecked_add(12u64)).unwrap();
            mem.write_obj(i + 1, at.unchecked_add(14u64)).unwrap();
        };
        desc(0, 0x4000, 16, 1);
        for i in 1..=NSEG {
            desc(i, 0x80000, SEG, 1);
        }
        desc(NSEG + 1, 0x5000, 1, 2);
        mem.write_obj(RequestHeader { request_type: VIRTIO_BLK_T_OUT, sector: 0, ..Default::default() }, GuestAddress(0x4000)).unwrap();
        let head = DescriptorChain::checked_new(&mem, GuestAddress(0), 0x100, 0).unwrap();
        let mut reader = Reader::new(&mem, head).unwrap();
        let header: RequestHeader = reader.read_obj().unwrap();
        let mut w = status_writer(&mem, 0x6000);
        BlockWorker::process_request(header, &mut reader, &mut w, &d).unwrap();
        let total: usize = hook.take().len();
        let largest = hook.largest.load(Ordering::Relaxed);
        println!("W2 aliasing: {total} bytes reported for a 64 MiB request, largest piece {largest} bytes");
        assert_eq!(total, NSEG as usize * SEG as usize);
        assert!(largest <= 1 << 20);
    }
}
