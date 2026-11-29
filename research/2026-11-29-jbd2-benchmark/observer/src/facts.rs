//! The record's file facts, one JSON line each, as the observers write them. `src` is ("c",
//! commit id) for the jbd2 tap and ("m", mark id) for compare-only marks.

use std::fs::File;
use std::io::{BufWriter, Write};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::ext4::Kind;

pub struct Fact {
    op: &'static str,
    body: String,
    src: (&'static str, u64),
}

/// A path as `ckptread.py` prints it: UTF-8 where it is, `\xNN` for bytes that are not.
pub fn show(p: &[u8]) -> Vec<u8> {
    let mut out = vec![];
    for c in p.utf8_chunks() {
        out.extend_from_slice(c.valid().as_bytes());
        for b in c.invalid() {
            out.extend_from_slice(format!("\\x{b:02x}").as_bytes());
        }
    }
    out
}

fn js(p: &[u8]) -> String {
    let mut s = String::with_capacity(p.len() + 2);
    s.push('"');
    for ch in String::from_utf8_lossy(&show(p)).chars() {
        match ch {
            '"' => s.push_str("\\\""),
            '\\' => s.push_str("\\\\"),
            c if (c as u32) < 0x20 => s.push_str(&format!("\\u{:04x}", c as u32)),
            c => s.push(c),
        }
    }
    s.push('"');
    s
}

impl Fact {
    fn new(src: (&'static str, u64), op: &'static str, body: String) -> Fact {
        Fact { op, body, src }
    }
    pub fn create(src: (&'static str, u64), id: (u32, u32), kind: Kind, size: u64, mode: u16, path: &[u8]) -> Fact {
        Fact::new(
            src,
            "create",
            format!(
                "\"ino\":{},\"gen\":{},\"kind\":\"{}\",\"size\":{size},\"mode\":\"{mode:o}\",\"path\":{}",
                id.0,
                id.1,
                kind.name(),
                js(path)
            ),
        )
    }
    pub fn simple(src: (&'static str, u64), op: &'static str, id: (u32, u32), kind: Kind, path: &[u8]) -> Fact {
        let k = if kind == Kind::Other { String::new() } else { format!(",\"kind\":\"{}\"", kind.name()) };
        Fact::new(src, op, format!("\"ino\":{},\"gen\":{}{k},\"path\":{}", id.0, id.1, js(path)))
    }
    pub fn rename(src: (&'static str, u64), id: (u32, u32), kind: Kind, from: &[u8], to: &[u8]) -> Fact {
        Fact::new(
            src,
            "rename",
            format!(
                "\"ino\":{},\"gen\":{},\"kind\":\"{}\",\"from\":{},\"path\":{}",
                id.0,
                id.1,
                kind.name(),
                js(from),
                js(to)
            ),
        )
    }
    pub fn change(src: (&'static str, u64), id: (u32, u32), kind: Kind, size: u64, mode: u16, fields: &[&str], path: &[u8]) -> Fact {
        Fact::new(
            src,
            "change",
            format!(
                "\"ino\":{},\"gen\":{},\"kind\":\"{}\",\"size\":{size},\"mode\":\"{mode:o}\",\"what\":\"{}\",\"path\":{}",
                id.0,
                id.1,
                kind.name(),
                fields.join(","),
                js(path)
            ),
        )
    }
    pub fn write(src: (&'static str, u64), id: (u32, u32), blocks: u64, path: &[u8]) -> Fact {
        Fact::new(src, "write", format!("\"ino\":{},\"gen\":{},\"blocks\":{blocks},\"path\":{}", id.0, id.1, js(path)))
    }
    pub fn unowned(src: (&'static str, u64), ranges: &[(u64, u64)]) -> Fact {
        let n: u64 = ranges.iter().map(|r| r.1).sum();
        let shown: Vec<String> = ranges.iter().take(16).map(|(s, l)| format!("[{s},{l}]")).collect();
        Fact::new(src, "unowned", format!("\"blocks\":{n},\"ranges\":[{}]", shown.join(",")))
    }
    pub fn gap(src: (&'static str, u64), why: &str) -> Fact {
        Fact::new(src, "gap", format!("\"why\":{}", js(why.as_bytes())))
    }
}

pub fn now_ns() -> u128 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
}

pub struct Facts {
    out: BufWriter<File>,
    /// The commit a mark's fact comes from, written beside the mark.
    pub commit: Option<u64>,
    pub lines: u64,
    pub bytes: u64,
    pub by_op: std::collections::BTreeMap<&'static str, u64>,
}

impl Facts {
    pub fn create(path: &str) -> std::io::Result<Facts> {
        Ok(Facts {
            out: BufWriter::with_capacity(1 << 20, File::create(path)?),
            commit: None,
            lines: 0,
            bytes: 0,
            by_op: Default::default(),
        })
    }

    pub fn put(&mut self, f: Fact) {
        let c = self.commit.map(|c| format!("\"c\":{c},")).unwrap_or_default();
        let line = format!("{{\"t\":{},\"{}\":{},{c}\"op\":\"{}\",{}}}\n", now_ns(), f.src.0, f.src.1, f.op, f.body);
        self.lines += 1;
        self.bytes += line.len() as u64;
        *self.by_op.entry(f.op).or_default() += 1;
        let _ = self.out.write_all(line.as_bytes());
    }

    /// A line that delimits the harness's steps; not a fact, and not counted.
    pub fn label(&mut self, text: &str) {
        let line = format!("{{\"t\":{},\"op\":\"label\",\"text\":{}}}\n", now_ns(), js(text.as_bytes()));
        let _ = self.out.write_all(line.as_bytes());
    }

    pub fn flush(&mut self) {
        let _ = self.out.flush();
    }
}
