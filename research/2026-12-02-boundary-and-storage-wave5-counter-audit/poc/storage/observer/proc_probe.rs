
/// Test access to the tap, appended to the tests' copy of this file: a `Proc` built on
/// a shadow and an observer, handed journal blocks as the ring hands them.
pub mod probe {
    use super::*;

    pub struct Tap(Proc);

    impl Tap {
        pub fn new(obs: Arc<Observer>, sh: Shadow, facts: Facts, commits_path: &str) -> Tap {
            Tap(Proc {
                obs,
                sh,
                facts,
                commits: BufWriter::new(File::create(commits_path).unwrap()),
                disk_path: String::new(),
                label: String::new(),
                next_seq: None,
                next_pos: None,
                stale: false,
                gaps: 0,
                txns: 0,
                blocks_applied: 0,
                checksums: 0,
                bytes_read: 0,
                work_ns: 0,
                rounds: 0,
                tally: Default::default(),
                jcache: HashMap::new(),
                seq_first: BTreeMap::new(),
                seen_drops: 0,
                last_commit: Instant::now(),
                mark: 0,
                resyncs: 0,
                last_txn: Instant::now(),
                stall_said: false,
                wraps: 0,
                rebuild_log: vec![],
                rejected: 0,
            })
        }
        pub fn block(&mut self, pos: u32, data: &[u8]) {
            self.0.on_block(pos, data);
        }
        /// (blocks held, transaction starts held)
        pub fn held(&self) -> (usize, usize) {
            (self.0.jcache.len(), self.0.seq_first.len())
        }
        /// Every start held names a block held, of its sequence.
        pub fn starts_consistent(&self) -> bool {
            self.0.seq_first.iter().all(|(s, p)| self.0.jcache.get(p).is_some_and(|b| be32(b, 0) == MAGIC && be32(b, 8) == *s))
        }
        /// (transactions applied, commit blocks rejected, gaps)
        pub fn counts(&self) -> (u64, u64, u64) {
            (self.0.txns, self.0.rejected, self.0.gaps)
        }
        pub fn next_seq(&self) -> Option<u32> {
            self.0.next_seq
        }
        pub fn shadow(&self) -> &Shadow {
            &self.0.sh
        }
        pub fn stale(&self) -> bool {
            self.0.stale
        }
    }
}
