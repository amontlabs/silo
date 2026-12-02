// Wave 2F test (1 December 2026), appended to a copy of
// 2026-11-30-kernel-ring-v2-and-matching/launcher/src/boundary.rs (built as a library on its own,
// with or without fix-relay-drop-unreadable.diff). It hands the relay's `look` the Ethernet frames
// that frag_wave2_test.go sent through gvproxy's stack, read from $W2_FRAMES, and prints, for each
// case, how many lines the relay wrote and how many frames it let through to gvproxy.
#[cfg(test)]
mod wave2 {
    use super::*;

    /// `look` returns nothing in the relay as written (every frame goes on), and whether the frame
    /// may go on once the fix is applied.
    trait Pass {
        fn pass(self) -> bool;
    }
    impl Pass for () {
        fn pass(self) -> bool {
            true
        }
    }
    impl Pass for bool {
        fn pass(self) -> bool {
            self
        }
    }

    fn unhex(s: &str) -> Vec<u8> {
        (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
    }

    #[test]
    fn w2_relay_on_the_fragmented_syn_frames() {
        let path = std::env::var("W2_FRAMES").expect("W2_FRAMES");
        let text = std::fs::read_to_string(path).unwrap();
        let mut cases: Vec<(String, Vec<Vec<u8>>)> = vec![];
        for l in text.lines() {
            let (c, h) = l.split_once(' ').unwrap();
            match cases.last_mut() {
                Some((n, fs)) if n == c => fs.push(unhex(h)),
                _ => cases.push((c.to_string(), vec![unhex(h)])),
            }
        }
        for (c, frames) in cases {
            let b = Boundary::default();
            let mut through = 0;
            for f in &frames {
                if b.look(f).pass() {
                    through += 1;
                }
            }
            println!(
                "W2 relay C{c}: {} line(s) written, {through} of {} frame(s) let through to gvproxy",
                b.n.load(Relaxed),
                frames.len()
            );
        }
    }
}
