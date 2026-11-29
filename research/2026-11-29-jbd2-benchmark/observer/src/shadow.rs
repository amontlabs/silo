//! The host's copy of a guest ext4 filesystem's metadata, kept current one committed jbd2
//! transaction at a time, and the file facts each transaction makes: what was created, deleted,
//! renamed (exactly, by inode and generation), changed and written, and the blocks written that no
//! file, metadata or journal owns.

use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::io::Write;

use crate::ext4::{self, BS, Blk, Extent, Geo, Inode, Kind, R, in_ranges};
use crate::facts::{Fact, Facts};
use crate::jbd2::{self, JSuper, Parse};

#[derive(Clone)]
pub struct Node {
    pub rec: Inode,
    pub extents: Vec<Extent>,
    pub tree: Vec<u64>,
}

#[derive(Default, Clone)]
pub struct Dir {
    pub blocks: Vec<u64>,
    pub by_block: HashMap<u64, Vec<(u32, Box<[u8]>)>>,
    pub names: HashMap<Box<[u8]>, u32>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Role {
    DirBlock(u32),
    Tree(u32),
}

/// What happened to the blocks written between two transactions.
#[derive(Default, Debug, Clone, Copy)]
pub struct WriteTally {
    pub file_blocks: u64,
    pub meta_blocks: u64,
    pub journal_blocks: u64,
    pub freed_file_blocks: u64,
    pub unowned_blocks: u64,
    pub outside_blocks: u64,
    pub discard_blocks: u64,
    pub pending_blocks: u64,
    pub folded_writes: u64,
    pub transient_blocks: u64,
}

#[derive(Clone)]
pub struct Shadow {
    pub geo: Geo,
    pub part_off: u64,
    pub part_len: u64,
    pub blocks: HashMap<u64, Blk>,
    pub inodes: HashMap<u32, Node>,
    pub dirs: HashMap<u32, Dir>,
    pub names_of: HashMap<u32, Vec<(u32, Box<[u8]>)>>,
    owner: BTreeMap<u64, (u64, u32)>,
    role: HashMap<u64, Role>,
    pub static_meta: Vec<(u64, u64)>,
    pub journal: Vec<(u64, u64)>,
    /// Journal position to filesystem block.
    pub jmap: Vec<u64>,
    pub jsb: JSuper,
    freed: VecDeque<(u64, u64, u64, u32, u32)>,
    /// Blocks written that nothing owned when last looked at: (block, rounds seen unowned).
    pending: BTreeMap<u64, u32>,
    pub round: u64,
    pub txns: u64,
    /// Where the log continues after the transactions replayed at load, if any were.
    pub log_end: Option<u32>,
    /// Block bitmaps logged by recent transactions, with the round that saw them.
    bitmaps_logged: HashMap<u64, u64>,
    bbitmap_group: HashMap<u64, u32>,
    /// Files whose content a fact of this round already says changed.
    content_said: HashSet<(u32, u32)>,
}

impl Shadow {
    /// Builds the shadow from a filesystem at rest (no guest running), replaying its journal
    /// first if it was not closed cleanly. `read(off, len)` reads the whole disk.
    pub fn load(read: &dyn Fn(u64, usize) -> Vec<u8>, label: &str) -> R<Shadow> {
        let (part_off, part_len) = ext4::gpt_partition(read, label)?;
        let disk_block = |b: u64| -> R<Blk> {
            if (b + 1) * BS > part_len {
                crate::refuse!("block-past-end {b}");
            }
            Ok(read(part_off + b * BS, BS as usize).into())
        };
        let sb = read(part_off + 1024, 1024);
        let geo = Geo::parse(&sb, &mut |b| disk_block(b))?;
        let (jb, off) = geo.inode_loc(geo.journal_ino);
        let jin = Inode::parse(&disk_block(jb)?[off..off + geo.isize as usize]);
        let mut jext = vec![];
        ext4::extents(&jin, &mut |b| disk_block(b), &mut jext, &mut vec![])?;
        jext.sort_by_key(|e| e.lblk);
        let mut jmap = vec![];
        for e in &jext {
            if e.lblk as usize != jmap.len() {
                crate::refuse!("journal-hole");
            }
            jmap.extend((0..e.len as u64).map(|i| e.pblk + i));
        }
        let jsb = JSuper::parse(&disk_block(jmap[0])?)?;
        if jsb.maxlen as usize > jmap.len() {
            crate::refuse!("journal-short");
        }
        let journal = ext4::merge(jext.iter().map(|e| (e.pblk, e.len as u64)).collect());
        let mut s = Shadow {
            static_meta: geo.static_meta(),
            geo,
            part_off,
            part_len,
            blocks: HashMap::new(),
            inodes: HashMap::new(),
            dirs: HashMap::new(),
            names_of: HashMap::new(),
            owner: BTreeMap::new(),
            role: HashMap::new(),
            journal,
            jmap,
            jsb,
            freed: VecDeque::new(),
            pending: BTreeMap::new(),
            round: 0,
            txns: 0,
            log_end: None,
            bitmaps_logged: HashMap::new(),
            bbitmap_group: HashMap::new(),
            content_said: HashSet::new(),
        };
        s.bbitmap_group = s.geo.bbitmap.iter().enumerate().map(|(g, b)| (*b, g as u32)).collect();
        // A journal left with transactions in it: lay them over the disk, as mount would.
        if s.jsb.start != 0 {
            let (mut pos, mut seq) = (s.jsb.start, s.jsb.sequence);
            loop {
                let jm = s.jmap.clone();
                match jbd2::parse_txn(&s.jsb.clone(), &mut |p| disk_block(jm[p as usize]).ok(), pos, seq) {
                    Parse::Done(t) => {
                        for (b, d) in t.blocks {
                            s.blocks.insert(b, d);
                        }
                        pos = t.end;
                        s.log_end = Some(pos);
                        seq = seq.wrapping_add(1);
                    }
                    Parse::Bad(r) => crate::refuse!("{r}"),
                    _ => break,
                }
            }
            s.jsb.sequence = seq;
        }
        let mut overlay = s.blocks.clone();
        let mut get = |b: u64| -> R<Blk> {
            if let Some(d) = overlay.get(&b) {
                return Ok(d.clone());
            }
            let d = disk_block(b)?;
            overlay.insert(b, d.clone());
            Ok(d)
        };
        let per = s.geo.inodes_per_block();
        for g in 0..s.geo.ngroups {
            if s.geo.bg_flags[g as usize] & 1 != 0 {
                continue;
            }
            let used = s.geo.ipg - s.geo.itable_unused[g as usize].min(s.geo.ipg);
            let nblocks = used.div_ceil(per) as u64;
            for k in 0..nblocks {
                let b = s.geo.itable[g as usize] + k;
                let d = get(b)?;
                s.blocks.insert(b, d.clone());
                for i in 0..per {
                    let ino = g * s.geo.ipg + k as u32 * per + i + 1;
                    let o = (i * s.geo.isize) as usize;
                    let rec = Inode::parse(&d[o..o + s.geo.isize as usize]);
                    if !rec.kept() || ino == s.geo.journal_ino {
                        continue;
                    }
                    let mut ext = vec![];
                    let mut tree = vec![];
                    if ino >= 11 || ino == 2 {
                        ext4::extents(&rec, &mut get, &mut ext, &mut tree)?;
                    }
                    s.inodes.insert(ino, Node { rec, extents: ext, tree });
                }
            }
        }
        let inos: Vec<u32> = s.inodes.keys().copied().collect();
        for ino in inos {
            s.own(ino);
            for t in s.inodes[&ino].tree.clone() {
                let d = get(t)?;
                s.blocks.insert(t, d);
            }
        }
        let dir_inos: Vec<u32> =
            s.inodes.iter().filter(|(_, n)| n.rec.kind() == Kind::Dir).map(|(i, _)| *i).collect();
        for d in dir_inos {
            let blocks: Vec<u64> = s.dir_blocks(d);
            let mut dir = Dir::default();
            for b in blocks {
                let data = get(b)?;
                s.blocks.insert(b, data.clone());
                let mut es = vec![];
                ext4::dir_entries(&data, &mut es)?;
                for (ino, _, name) in &es {
                    dir.names.insert(name.clone(), *ino);
                }
                dir.by_block.insert(b, es.into_iter().map(|(i, _, n)| (i, n)).collect());
                dir.blocks.push(b);
            }
            s.dirs.insert(d, dir);
        }
        for (d, dir) in &s.dirs {
            for (name, ino) in &dir.names {
                s.names_of.entry(*ino).or_default().push((*d, name.clone()));
            }
        }
        Ok(s)
    }

    fn dir_blocks(&self, d: u32) -> Vec<u64> {
        let Some(n) = self.inodes.get(&d) else { return vec![] };
        let mut ext = n.extents.clone();
        ext.sort_by_key(|e| e.lblk);
        ext.iter().flat_map(|e| (0..e.len as u64).map(move |i| e.pblk + i)).collect()
    }

    /// Records which blocks inode `ino` owns.
    fn own(&mut self, ino: u32) {
        let n = &self.inodes[&ino];
        let dir = n.rec.kind() == Kind::Dir;
        for e in &n.extents {
            if e.len == 0 {
                continue;
            }
            self.owner.insert(e.pblk, (e.len as u64, ino));
            if dir {
                for i in 0..e.len as u64 {
                    self.role.insert(e.pblk + i, Role::DirBlock(ino));
                }
            }
        }
        for t in &n.tree {
            self.role.insert(*t, Role::Tree(ino));
        }
        if n.rec.acl != 0 {
            self.role.insert(n.rec.acl, Role::Tree(ino));
        }
    }

    fn disown(&mut self, ino: u32) {
        let Some(n) = self.inodes.get(&ino) else { return };
        let generation = n.rec.generation;
        let dir = n.rec.kind() == Kind::Dir;
        let exts = n.extents.clone();
        let tree = n.tree.clone();
        let acl = n.rec.acl;
        for e in exts {
            if self.owner.get(&e.pblk).is_some_and(|(_, o)| *o == ino) {
                self.owner.remove(&e.pblk);
            }
            if dir {
                for i in 0..e.len as u64 {
                    if self.role.get(&(e.pblk + i)) == Some(&Role::DirBlock(ino)) {
                        self.role.remove(&(e.pblk + i));
                    }
                }
            }
            self.freed.push_back((self.round, e.pblk, e.len as u64, ino, generation));
        }
        for t in tree.into_iter().chain((acl != 0).then_some(acl)) {
            if self.role.get(&t) == Some(&Role::Tree(ino)) {
                self.role.remove(&t);
            }
        }
    }

    fn owner_of(&self, b: u64) -> Option<u32> {
        let (s, (l, ino)) = self.owner.range(..=b).next_back()?;
        (b < s + l).then_some(*ino)
    }

    pub fn pending_count(&self) -> usize {
        self.pending.len()
    }

    pub fn path(&self, ino: u32) -> Vec<u8> {
        let mut parts: Vec<&[u8]> = vec![];
        let mut cur = ino;
        let mut guard = 0;
        while cur != 2 && guard < 4096 {
            guard += 1;
            match self.names_of.get(&cur).and_then(|v| v.first()) {
                Some((p, n)) => {
                    parts.push(n);
                    cur = *p;
                }
                None => return format!("<orphan {ino}>").into_bytes(),
            }
        }
        let mut out = vec![];
        for p in parts.iter().rev() {
            out.push(b'/');
            out.extend_from_slice(p);
        }
        if out.is_empty() {
            out.push(b'/');
        }
        out
    }

    fn entry_path(&self, dir: u32, name: &[u8]) -> Vec<u8> {
        let mut p = self.path(dir);
        if p != b"/" {
            p.push(b'/');
        } else {
            p.clear();
            p.push(b'/');
        }
        p.extend_from_slice(name);
        p
    }

    /// Applies one committed transaction and writes the file facts it makes.
    pub fn apply(&mut self, t: &jbd2::Txn, facts: &mut Facts, src: (&'static str, u64)) -> R<()> {
        self.txns += 1;
        let mut itable_changed: Vec<(u64, Option<Blk>, Blk)> = vec![];
        let mut other_changed: Vec<(u64, Option<Blk>)> = vec![];
        let mut seen = HashSet::new();
        // A transaction may log a block once; keep its last copy if it logs it twice.
        for (b, data) in t.blocks.iter().rev() {
            if !seen.insert(*b) {
                continue;
            }
            if *b >= self.geo.blocks_count {
                crate::refuse!("journal-block-past-end {b}");
            }
            if self.bbitmap_group.contains_key(b) {
                self.bitmaps_logged.insert(*b, self.round);
            }
            let old = self.blocks.insert(*b, data.clone());
            if self.geo.itable_block(*b).is_some() {
                itable_changed.push((*b, old, data.clone()));
            } else {
                other_changed.push((*b, old));
            }
        }
        // Inodes.
        let isz = self.geo.isize as usize;
        let mut old_recs: HashMap<u32, Option<Inode>> = HashMap::new();
        for (b, old, new) in &itable_changed {
            let first = self.geo.itable_block(*b).unwrap();
            for i in 0..self.geo.inodes_per_block() {
                let o = i as usize * isz;
                if old.as_ref().is_some_and(|od| od[o..o + isz] == new[o..o + isz]) {
                    continue;
                }
                let ino = first + i;
                if ino == self.geo.journal_ino || (ino < 11 && ino != 2) {
                    continue;
                }
                let before = self.inodes.get(&ino).map(|n| n.rec.clone());
                let after = Inode::parse(&new[o..o + isz]);
                if before.as_ref() == Some(&after) || (before.is_none() && !after.kept()) {
                    continue;
                }
                old_recs.insert(ino, before);
            }
        }
        // Inodes whose extent tree changed through a tree block.
        for (b, _) in &other_changed {
            if let Some(Role::Tree(ino)) = self.role.get(b) {
                old_recs.entry(*ino).or_insert_with(|| self.inodes.get(ino).map(|n| n.rec.clone()));
            }
        }
        let mut dirs_touched: HashMap<u32, Vec<u64>> = HashMap::new();
        let mut old_dirs: HashMap<u32, Vec<u64>> = HashMap::new();
        let mut extents_changed: HashSet<u32> = HashSet::new();
        let changed: Vec<u32> = old_recs.keys().copied().collect();
        for ino in &changed {
            let (b, o) = self.geo.inode_loc(*ino);
            let Some(blk) = self.blocks.get(&b).cloned() else { continue };
            let rec = Inode::parse(&blk[o..o + isz]);
            let was_dir = self.inodes.get(ino).is_some_and(|n| n.rec.kind() == Kind::Dir);
            if was_dir {
                old_dirs.insert(*ino, self.dir_blocks(*ino));
            }
            let old_ext = self.inodes.get(ino).map(|n| (n.extents.clone(), n.tree.clone()));
            self.disown(*ino);
            if rec.kept() {
                let mut ext = vec![];
                let mut tree = vec![];
                let blocks = &self.blocks;
                ext4::extents(
                    &rec,
                    &mut |x| match blocks.get(&x) {
                        Some(d) => Ok(d.clone()),
                        None => crate::refuse!("extent-block-unknown {x}"),
                    },
                    &mut ext,
                    &mut tree,
                )?;
                if old_ext.as_ref().is_none_or(|(e, tr)| *e != ext || *tr != tree) {
                    extents_changed.insert(*ino);
                }
                self.inodes.insert(*ino, Node { rec, extents: ext, tree });
                self.own(*ino);
                // A directory that grew, shrank, or whose number now holds something else.
                let nb = if self.inodes[ino].rec.kind() == Kind::Dir { self.dir_blocks(*ino) } else { vec![] };
                let ob = old_dirs.get(ino).cloned().unwrap_or_default();
                if nb != ob {
                    let e = dirs_touched.entry(*ino).or_default();
                    e.extend(nb.iter().filter(|x| !ob.contains(x)));
                    e.extend(ob.iter().filter(|x| !nb.contains(x)));
                }
            } else {
                // Freed: forget it; a directory loses all its blocks.
                if let Some(ob) = old_dirs.get(ino) {
                    dirs_touched.entry(*ino).or_default().extend(ob.iter().copied());
                }
                self.inodes.remove(ino);
            }
        }
        for (b, _) in &other_changed {
            if let Some(Role::DirBlock(d)) = self.role.get(b) {
                dirs_touched.entry(*d).or_default().push(*b);
            }
        }
        // Directory entries: net removals and additions per directory.
        let mut removed: Vec<(u32, Box<[u8]>, u32)> = vec![];
        let mut added: Vec<(u32, Box<[u8]>, u32)> = vec![];
        let mut dir_updates: Vec<(u32, Vec<(u64, Option<Vec<(u32, Box<[u8]>)>>)>)> = vec![];
        for (d, mut blocks) in dirs_touched {
            blocks.sort();
            blocks.dedup();
            let live = self.inodes.get(&d).is_some_and(|n| n.rec.kind() == Kind::Dir);
            let cur = if live { self.dir_blocks(d) } else { vec![] };
            let dir = self.dirs.entry(d).or_default();
            let mut old_ms: HashMap<(u32, Box<[u8]>), i32> = HashMap::new();
            let mut ups = vec![];
            for b in blocks {
                if let Some(old) = dir.by_block.get(&b) {
                    for (i, n) in old {
                        *old_ms.entry((*i, n.clone())).or_default() -= 1;
                    }
                }
                if cur.contains(&b) {
                    let data = self.blocks.get(&b).cloned();
                    let Some(data) = data else { crate::refuse!("dir-block-unknown {b}") };
                    let mut es = vec![];
                    ext4::dir_entries(&data, &mut es)?;
                    let es: Vec<(u32, Box<[u8]>)> = es.into_iter().map(|(i, _, n)| (i, n)).collect();
                    for (i, n) in &es {
                        *old_ms.entry((*i, n.clone())).or_default() += 1;
                    }
                    ups.push((b, Some(es)));
                } else {
                    ups.push((b, None));
                }
            }
            for ((i, n), c) in old_ms {
                if c < 0 {
                    removed.push((d, n, i));
                } else if c > 0 {
                    added.push((d, n, i));
                }
            }
            dir_updates.push((d, ups));
        }
        // Identities, before and after.
        let gen_before = |ino: u32, s: &Shadow| -> u32 {
            match old_recs.get(&ino) {
                Some(Some(r)) => r.generation,
                Some(None) => u32::MAX,
                None => s.inodes.get(&ino).map(|n| n.rec.generation).unwrap_or(u32::MAX),
            }
        };
        let removed_paths: Vec<Vec<u8>> =
            removed.iter().map(|(d, n, _)| self.entry_path(*d, n)).collect();
        // Paths before the transaction of inodes whose number may have gone to a new file.
        let mut pre_paths: HashMap<u32, Vec<Vec<u8>>> = HashMap::new();
        for (ino, before) in &old_recs {
            let Some(b) = before else { continue };
            let now_gen = self.inodes.get(ino).map(|n| n.rec.generation);
            if b.linked() && now_gen.is_some_and(|g| g != b.generation) {
                let names = self.names_of.get(ino).cloned().unwrap_or_default();
                pre_paths.insert(*ino, names.iter().map(|(d, n)| self.entry_path(*d, n)).collect());
            }
        }
        let removed_ids: Vec<(u32, u32)> =
            removed.iter().map(|(_, _, i)| (*i, gen_before(*i, self))).collect();
        // Apply the entry changes.
        for (d, ups) in dir_updates {
            let live = self.inodes.get(&d).is_some_and(|n| n.rec.kind() == Kind::Dir);
            let cur_blocks = self.dir_blocks(d);
            let dir = self.dirs.get_mut(&d).unwrap();
            for (b, es) in ups {
                match es {
                    Some(es) => {
                        dir.by_block.insert(b, es);
                    }
                    None => {
                        dir.by_block.remove(&b);
                    }
                }
            }
            if !live {
                self.dirs.remove(&d);
            } else {
                dir.blocks = cur_blocks;
            }
        }
        for ((d, n, i), _) in removed.iter().zip(&removed_paths) {
            if let Some(dir) = self.dirs.get_mut(d) {
                if dir.names.get(n) == Some(i) {
                    dir.names.remove(n);
                }
            }
            if let Some(v) = self.names_of.get_mut(i) {
                v.retain(|(pd, pn)| !(pd == d && pn == n));
                if v.is_empty() {
                    self.names_of.remove(i);
                }
            }
        }
        for (d, n, i) in &added {
            if let Some(dir) = self.dirs.get_mut(d) {
                dir.names.insert(n.clone(), *i);
            }
            self.names_of.entry(*i).or_default().push((*d, n.clone()));
        }
        // Facts.
        let gen_after = |ino: u32, s: &Shadow| s.inodes.get(&ino).map(|n| n.rec.generation).unwrap_or(u32::MAX);
        let mut used_rem = vec![false; removed.len()];
        let mut explained: HashSet<(u32, u32)> = HashSet::new();
        for (d, n, i) in &added {
            let id = (*i, gen_after(*i, self));
            let path = self.entry_path(*d, n);
            let node = self.inodes.get(i);
            let kind = node.map(|n| n.rec.kind()).unwrap_or(Kind::Other);
            if let Some(k) = (0..removed.len()).find(|k| !used_rem[*k] && removed_ids[*k] == id) {
                used_rem[k] = true;
                explained.insert(id);
                facts.put(Fact::rename(src, id, kind, &removed_paths[k], &path));
                continue;
            }
            let existed = match old_recs.get(i) {
                Some(Some(r)) => r.linked() && r.generation == id.1,
                Some(None) => false,
                None => true,
            };
            explained.insert(id);
            if existed {
                facts.put(Fact::simple(src, "link", id, kind, &path));
            } else {
                let size = node.map(|n| n.rec.size).unwrap_or(0);
                let mode = node.map(|n| n.rec.mode & 0o7777).unwrap_or(0);
                self.content_said.insert(id);
                facts.put(Fact::create(src, id, kind, size, mode, &path));
            }
        }
        for k in 0..removed.len() {
            if used_rem[k] {
                continue;
            }
            let id = removed_ids[k];
            let i = removed[k].2;
            let alive = self.inodes.get(&i).is_some_and(|n| n.rec.linked() && n.rec.generation == id.1);
            explained.insert(id);
            facts.put(Fact::simple(src, if alive { "unlink" } else { "delete" }, id, Kind::Other, &removed_paths[k]));
        }
        // Changes to files that stayed.
        let mut changed_sorted = changed.clone();
        changed_sorted.sort();
        for ino in changed_sorted {
            let Some(Some(before)) = old_recs.get(&ino) else { continue };
            let Some(now) = self.inodes.get(&ino) else { continue };
            if !before.linked() {
                continue;
            }
            if before.generation != now.rec.generation {
                // The name stayed and its inode number was given to a new file: the old file
                // went and a new one came, which the directory entries alone do not show.
                let (old_id, new_id) = ((ino, before.generation), (ino, now.rec.generation));
                if explained.contains(&old_id) || explained.contains(&new_id) {
                    continue;
                }
                let names = self.names_of.get(&ino).cloned().unwrap_or_default();
                let r = now.rec.clone();
                for path in pre_paths.remove(&ino).unwrap_or_default() {
                    facts.put(Fact::simple(src, "delete", old_id, Kind::Other, &path));
                }
                for (d, n) in names {
                    let path = self.entry_path(d, &n);
                    facts.put(Fact::create(src, new_id, r.kind(), r.size, r.mode & 0o7777, &path));
                }
                self.content_said.insert(new_id);
                continue;
            }
            if !now.rec.linked() {
                continue;
            }
            let after = &now.rec;
            let kind = after.kind();
            let mut fields: Vec<&str> = vec![];
            if before.mode != after.mode {
                fields.push("mode");
            }
            if before.uid != after.uid || before.gid != after.gid {
                fields.push("owner");
            }
            if kind != Kind::Dir {
                if before.size != after.size {
                    fields.push("size");
                }
                if before.mtime != after.mtime || before.mtime_extra != after.mtime_extra {
                    fields.push("mtime");
                }
                if extents_changed.contains(&ino) {
                    fields.push("blocks");
                }
                if before.acl != after.acl {
                    fields.push("xattr");
                }
            }
            if fields.is_empty() {
                continue;
            }
            let id = (ino, after.generation);
            if explained.contains(&id) && fields == ["mtime"] {
                continue;
            }
            if fields.contains(&"size") || fields.contains(&"blocks") {
                self.content_said.insert(id);
            }
            facts.put(Fact::change(src, id, kind, after.size, after.mode & 0o7777, &fields, &self.path(ino)));
        }
        Ok(())
    }

    fn freed_owner(&self, b: u64) -> Option<(u32, u32)> {
        self.freed.iter().rev().find(|(_, s, l, _, _)| b >= *s && b < s + l).map(|f| (f.3, f.4))
    }

    /// Names the owners of the blocks written since the last round. `ranges` are (kind, disk
    /// offset, length) from the write hook; kind 2 is a discard. Blocks no one owns wait one more
    /// round, since data reaches the disk before the transaction that gives it a file commits.
    /// `committed`: a transaction was applied since the last call, so blocks waiting for an
    /// owner have had their chance. `last`: settle every waiting block now.
    pub fn attribute(
        &mut self,
        ranges: &[(u8, u64, u64)],
        facts: &mut Facts,
        src: (&'static str, u64),
        committed: bool,
        last: bool,
    ) -> WriteTally {
        self.round += 1;
        while self.freed.front().is_some_and(|f| f.0 + 2 < self.round) {
            self.freed.pop_front();
        }
        let mut t = WriteTally::default();
        let mut per_file: BTreeMap<u32, u64> = BTreeMap::new();
        let mut unowned: Vec<u64> = vec![];
        let check = |s: &mut Shadow, b: u64, again: bool, t: &mut WriteTally, per_file: &mut BTreeMap<u32, u64>, unowned: &mut Vec<u64>| {
            if in_ranges(&s.journal, b) {
                t.journal_blocks += 1;
            } else if in_ranges(&s.static_meta, b) || s.role.contains_key(&b) {
                t.meta_blocks += 1;
            } else if let Some(ino) = s.owner_of(b) {
                if ino == s.geo.orphan_ino || s.inodes.get(&ino).is_some_and(|n| n.rec.kind() == Kind::Dir) {
                    t.meta_blocks += 1;
                } else {
                    t.file_blocks += 1;
                    *per_file.entry(ino).or_default() += 1;
                }
            } else if s.freed_owner(b).is_some() {
                t.freed_file_blocks += 1;
            } else if again || last {
                // Written where no committed state put a file. If a recent transaction logged
                // that group's block bitmap, a file was most likely given the block and freed it
                // again within one transaction; if not, nothing in the filesystem explains it.
                let g = ((b - s.geo.first_data) / s.geo.bpg as u64) as usize;
                let logged = s.geo.bbitmap.get(g).and_then(|bb| s.bitmaps_logged.get(bb)).is_some_and(|r| *r + 2 >= s.round);
                if logged {
                    t.transient_blocks += 1;
                } else {
                    t.unowned_blocks += 1;
                    unowned.push(b);
                }
            } else {
                t.pending_blocks += 1;
                s.pending.insert(b, if committed { 1 } else { 0 });
            }
        };
        let pend: Vec<(u64, u32)> = std::mem::take(&mut self.pending).into_iter().collect();
        for (b, seen) in pend {
            if committed || last {
                check(self, b, seen >= 1 || last, &mut t, &mut per_file, &mut unowned);
            } else {
                self.pending.insert(b, seen);
                t.pending_blocks += 1;
            }
        }
        for &(kind, off, len) in ranges {
            if len == 0 {
                continue;
            }
            if off < self.part_off || off >= self.part_off + self.part_len {
                t.outside_blocks += len.div_ceil(BS);
                continue;
            }
            let first = (off - self.part_off) / BS;
            let lastb = (off - self.part_off + len - 1) / BS;
            if kind == 2 {
                t.discard_blocks += lastb - first + 1;
                // A discard of free space says nothing of files; one of a file's blocks is a write.
                let from = self.owner.range(..=first).next_back().map(|(s, _)| *s).unwrap_or(first);
                let hits: Vec<(u64, u32)> = self
                    .owner
                    .range(from..=lastb)
                    .filter(|(s, (l, _))| **s + *l > first)
                    .map(|(s, (l, ino))| ((s + l).min(lastb + 1) - (*s).max(first), *ino))
                    .collect();
                for (n, ino) in hits {
                    if self.inodes.get(&ino).is_some_and(|x| x.rec.kind() != Kind::Dir) && ino != self.geo.orphan_ino {
                        *per_file.entry(ino).or_default() += n;
                    }
                }
                continue;
            }
            for b in first..=lastb {
                check(self, b, false, &mut t, &mut per_file, &mut unowned);
            }
        }
        let said = std::mem::take(&mut self.content_said);
        for (ino, n) in per_file {
            let Some(node) = self.inodes.get(&ino) else { continue };
            let id = (ino, node.rec.generation);
            // A file created, or whose size or blocks changed, in the transactions just applied
            // already has a fact saying its content changed.
            if said.contains(&id) {
                t.folded_writes += 1;
                continue;
            }
            facts.put(Fact::write(src, id, n, &self.path(ino)));
        }
        if !unowned.is_empty() {
            unowned.sort();
            unowned.dedup();
            let mut rs: Vec<(u64, u64)> = vec![];
            for b in unowned {
                match rs.last_mut() {
                    Some(l) if l.0 + l.1 == b => l.1 += 1,
                    _ => rs.push((b, 1)),
                }
            }
            facts.put(Fact::unowned(src, &rs));
        }
        t
    }

    /// Every path reachable from the root with its inode's identity, kind, size and mode.
    pub fn paths(&self) -> HashMap<Vec<u8>, ((u32, u32), Kind, u64, u16)> {
        let mut out = HashMap::new();
        let mut stack: Vec<(u32, Vec<u8>)> = vec![(2, b"/".to_vec())];
        let mut seen = HashSet::new();
        while let Some((d, p)) = stack.pop() {
            if !seen.insert(d) {
                continue;
            }
            let Some(dir) = self.dirs.get(&d) else { continue };
            for (name, ino) in &dir.names {
                let mut cp = p.clone();
                if cp != b"/" {
                    cp.push(b'/');
                }
                cp.extend_from_slice(name);
                let Some(n) = self.inodes.get(ino) else { continue };
                let r = &n.rec;
                out.insert(cp.clone(), ((*ino, r.generation), r.kind(), r.size, r.mode & 0o7777));
                if r.kind() == Kind::Dir {
                    stack.push((*ino, cp));
                }
            }
        }
        out
    }

    /// The facts that take `old` to `new`, from comparing them: what a checkpoint says when the
    /// stream was lost. A directory renamed is one rename; what moved with it is not repeated.
    pub fn reconcile(old: &Shadow, new: &Shadow, facts: &mut Facts, src: (&'static str, u64)) -> usize {
        let (a, b) = (old.paths(), new.paths());
        let mut ids_a: HashMap<(u32, u32), Vec<&Vec<u8>>> = HashMap::new();
        let mut ids_b: HashMap<(u32, u32), Vec<&Vec<u8>>> = HashMap::new();
        for (p, r) in &a {
            ids_a.entry(r.0).or_default().push(p);
        }
        for (p, r) in &b {
            ids_b.entry(r.0).or_default().push(p);
        }
        let mut n = 0;
        let mut moved: Vec<(Vec<u8>, Vec<u8>)> = vec![];
        let mut renames: Vec<((u32, u32), Kind, Vec<u8>, Vec<u8>)> = vec![];
        for (id, pa) in &ids_a {
            let Some(pb) = ids_b.get(id) else {
                for p in pa {
                    facts.put(Fact::simple(src, "delete", *id, Kind::Other, p));
                    n += 1;
                }
                continue;
            };
            let (mut pa, mut pb) = (pa.clone(), pb.clone());
            pa.sort();
            pb.sort();
            if pa == pb {
                continue;
            }
            if pa.len() == 1 && pb.len() == 1 {
                renames.push((*id, b[pb[0]].1, pa[0].clone(), pb[0].clone()));
                continue;
            }
            for p in pa.iter().filter(|p| !pb.contains(p)) {
                facts.put(Fact::simple(src, "unlink", *id, Kind::Other, p));
                n += 1;
            }
            for p in pb.iter().filter(|p| !pa.contains(p)) {
                facts.put(Fact::simple(src, "link", *id, b[*p].1, p));
                n += 1;
            }
        }
        renames.sort_by_key(|r| r.2.iter().filter(|c| **c == b'/').count());
        for (id, kind, from, to) in renames {
            let implied = moved.iter().any(|(f, t)| {
                from.len() > f.len() && from.starts_with(f) && from[f.len()] == b'/' && to.starts_with(t) && to[t.len()..] == from[f.len()..]
            });
            if kind == Kind::Dir {
                moved.push((from.clone(), to.clone()));
            }
            if !implied {
                facts.put(Fact::rename(src, id, kind, &from, &to));
                n += 1;
            }
        }
        for (id, pb) in &ids_b {
            if !ids_a.contains_key(id) {
                for p in pb {
                    let r = &b[*p];
                    facts.put(Fact::create(src, *id, r.1, r.2, r.3, p));
                    n += 1;
                }
            }
        }
        for (p, r) in &b {
            let Some(pa) = ids_a.get(&r.0) else { continue };
            let o = &a[pa[0]];
            if (r.1 != Kind::Dir && o.2 != r.2) || o.3 != r.3 || o.1 != r.1 {
                facts.put(Fact::change(src, r.0, r.1, r.2, r.3, &["reconciled"], p));
                n += 1;
            }
        }
        n
    }

    /// Every path reachable from the root, as `ckptread.py walk` prints them:
    /// inode, generation, kind, size, mode in octal, path; sorted by path.
    pub fn export(&self, out: &mut dyn Write) -> std::io::Result<usize> {
        let mut lines: Vec<(Vec<u8>, String)> = vec![];
        let mut stack: Vec<(u32, Vec<u8>)> = vec![(2, b"/".to_vec())];
        let mut seen = HashSet::new();
        while let Some((d, p)) = stack.pop() {
            if !seen.insert(d) {
                continue;
            }
            let Some(dir) = self.dirs.get(&d) else { continue };
            for (name, ino) in &dir.names {
                let mut cp = p.clone();
                if cp != b"/" {
                    cp.push(b'/');
                }
                cp.extend_from_slice(name);
                let Some(n) = self.inodes.get(ino) else {
                    lines.push((cp.clone(), format!("{ino}\t?\tmissing\t0\t0\t")));
                    continue;
                };
                let r = &n.rec;
                lines.push((
                    cp.clone(),
                    format!("{ino}\t{}\t{}\t{}\t{:o}\t", r.generation, r.kind().name(), r.size, r.mode & 0o7777),
                ));
                if r.kind() == Kind::Dir {
                    stack.push((*ino, cp));
                }
            }
        }
        lines.sort();
        for (p, l) in &lines {
            out.write_all(l.as_bytes())?;
            out.write_all(&crate::facts::show(p))?;
            out.write_all(b"\n")?;
        }
        Ok(lines.len())
    }
}
