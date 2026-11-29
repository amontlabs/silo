explainer({
  title: "How Silo checks its engine",
  answer: "Silo shrinks what bad states can exist, checks every rule on every step, and crashes a fake machine thousands of times.",
  scenes: [
    { caption: "Most bugs hide between two steps.",
      source: "Any message may be delayed without bound, dropped or reordered. Each fake driver misbehaves on purpose, according to a written fault model." },
    { caption: "First, make bad states impossible to write.",
      source: "Every state is one of a fixed list of cases, and every failure is part of a function's type, in a set the function names." },
    { caption: "Hammer the core with made-up histories.",
      source: "A simulator drives them with millions of random sequences of inputs, crashes included. On a failure the simulator removes inputs until the smallest failing sequence is left." },
    { caption: "Crash a fake disk on every single write.",
      source: "The core, the loop that feeds it and the recorder's storage reach the disk, the clock and the drivers only through interfaces given at start." },
    { caption: "Check that secrets never reach the disk.",
      source: "Every parser of bytes a computer controls is fuzzed, and every write is checked so no secret value reaches the disk." },
    { caption: "Lock every check into the build.",
      source: "A check counts only once it has caught a fault put in on purpose. A test file that nothing runs fails the check." },
  ],
  build(K, tl, scene, V) {
    // -------------------------------------------------------------------------
    // Scene 0: Most bugs hide between two steps
    // -------------------------------------------------------------------------
    const utSetup = K.card(215, 220, "setup test", { sub: "passes alone", icon: "check", tone: "ok", w: 230 });
    const utPort  = K.card(215, 480, "port test",  { sub: "passes alone", icon: "check", tone: "ok", w: 230 });
    const utSetupMark = K.mark(utSetup, "ok");
    const utPortMark  = K.mark(utPort, "ok");

    const tblComp = K.window(645, 220, "computers", { w: 340, icon: "database" });
    const rComp1  = tblComp.row("1  main  setting up", { mono: true, tone: "warn" });
    const tblPort = K.window(645, 480, "ports", { w: 340, icon: "plug" });
    const rPort1  = tblPort.row("port 1  on c1  :49152", { mono: true, tone: "warn" });

    const drv0     = K.card(1065, 350, "driver", { sub: "answers later", icon: "server", w: 210 });
    const lCompDrv = K.link(drv0, tblComp, { tone: "bad", from: "top", to: "right" });
    const lPortDrv = K.link(drv0, tblPort, { tone: "bad", from: "bottom", to: "right" });
    const ghostMark  = K.mark(tblPort, "bad");
    const ghostBadge = K.badge(tblPort, "ghost port leaked", { tone: "bad", side: "bottom", icon: "bug" });

    const s0All = [utSetup, utPort, utSetupMark, utPortMark, tblComp, rComp1, tblPort, rPort1, drv0, lCompDrv, lPortDrv, ghostMark, ghostBadge];

    scene(0);
    K.camera(null, { dur: 0 });
    K.appear([utSetup, utPort], { from: "left", stagger: 0.25, at: V.at(0, 0) + 0.1 });
    K.appear([utSetupMark, utPortMark], { from: "pop", stagger: 0.2, at: V.at(0, 1) + 0.2 });

    K.dim([utSetup, utPort, utSetupMark, utPortMark], { to: 0.28, at: V.at(0, 2) });
    K.appear([tblComp, tblPort, drv0], { from: "below", stagger: 0.18, at: V.at(0, 2) + 0.1 });

    K.appear(rComp1, { from: "fade", at: V.at(0, 3) + 0.1 });
    K.pulse(rComp1, { tone: "warn", at: "<0.2" });
    K.appear(rPort1, { from: "fade", at: V.word(0, 3, "open a port") });
    K.pulse(rPort1, { tone: "warn", at: "<0.2" });

    const chipFail = K.chip(0, 0, "setup failed", { tone: "bad", mono: true, size: 14 });
    K.draw(lCompDrv, { at: V.at(0, 4) });
    K.travel(chipFail, lCompDrv, { dur: 0.85, at: "<0.1" });
    K.relabel(rComp1, "1  main  (removed)", { at: ">-0.15" });
    K.recolor(rComp1, "bad", { at: "<" });

    const chipDone = K.chip(0, 0, "port done", { tone: "bad", mono: true, size: 14 });
    K.draw(lPortDrv, { at: V.word(0, 4, "port answer") - 0.15 });
    K.travel(chipDone, lPortDrv, { dur: 0.9, at: "<0.1" });
    K.relabel(rPort1, "port 1  c1 gone  :49152", { at: ">-0.15" });
    K.recolor(rPort1, "bad", { at: "<" });
    K.appear([ghostMark, ghostBadge], { from: "pop", at: "<0.15" });
    K.glow(tblPort, { tone: "bad", at: "<" });

    // -------------------------------------------------------------------------
    // Scene 1: First, make bad states impossible to write
    // -------------------------------------------------------------------------
    const typesWin = K.window(235, 340, "distinct types", { w: 290, icon: "code" });
    const tSecret  = typesWin.row("SecretName", { mono: true, tone: "you", meta: "kind A" });
    const tHost    = typesWin.row("Host",       { mono: true, tone: "accent", meta: "kind B" });
    const tEnv     = typesWin.row("EnvVar",     { mono: true, tone: "ok", meta: "kind C" });
    const mixBadge = K.badge(typesWin, "compiler blocks mix-ups", { tone: "ok", side: "bottom", icon: "shield" });

    const opsWin   = K.window(640, 210, "operations (one row)", { w: 350, icon: "layers" });
    const opRow1   = opsWin.row("op 1  +  effect: setup", { mono: true, tone: "accent" });
    const opRow2   = opsWin.row("op 2  +  effect: port",  { mono: true, tone: "accent" });

    const chkCard  = K.card(640, 495, "State.check()", { sub: "walks every table & link", icon: "shield", tone: "ok", w: 300 });
    const chkMark  = K.mark(chkCard, "ok");

    const gateDoc  = K.doc(1055, 340, "invariants.zig", { w: 280 });
    const gLines   = [
      "// new field added:",
      "new_id: ComputerId,",
      "// not classified yet",
      "@compileError(\"classify\")",
    ].map(s => gateDoc.line(s));
    const gateMark  = K.mark(gateDoc, "bad");
    const gateBadge = K.badge(gateDoc, "refuses to compile", { tone: "bad", side: "bottom", icon: "ban" });

    const lChkOps  = K.link(chkCard, opsWin, { tone: "ok", from: "top", to: "bottom" });
    const lChkGate = K.link(chkCard, gateDoc, { tone: "bad", from: "right", to: "left" });

    const s1All = [typesWin, tSecret, tHost, tEnv, mixBadge, opsWin, opRow1, opRow2, chkCard, chkMark, gateDoc, ...gLines, gateMark, gateBadge, lChkOps, lChkGate];

    scene(1);
    K.hide(s0All, { dur: 0.25 });
    K.camera(null, { dur: 0 });
    K.appear(typesWin, { from: "left", at: V.at(1, 0) + 0.15 });
    K.appear([tSecret, tHost, tEnv], { from: "fade", stagger: 0.25, at: V.at(1, 1) + 0.1 });
    K.appear(mixBadge, { from: "pop", at: V.word(1, 1, "cannot be mixed") });

    K.appear(opsWin, { from: "above", at: V.at(1, 2) });
    K.appear([opRow1, opRow2], { from: "fade", stagger: 0.2, at: "<0.25" });
    K.pulse(opsWin, { tone: "accent", at: V.word(1, 2, "one row") });

    K.appear(chkCard, { from: "below", at: V.at(1, 3) });
    K.draw(lChkOps, { at: V.word(1, 3, "walks every table") });
    K.appear(chkMark, { from: "pop", at: ">-0.1" });
    K.glow(chkCard, { tone: "ok", at: "<" });

    K.appear(gateDoc, { from: "right", at: V.at(1, 4) });
    K.appear(gLines, { from: "fade", stagger: 0.08, at: "<0.15" });
    K.draw(lChkGate, { at: V.word(1, 4, "will not compile") - 0.3 });
    K.recolor(gLines[3], "bad", { at: V.word(1, 4, "will not compile") });
    K.appear([gateMark, gateBadge], { from: "pop", at: "<0.1" });

    // -------------------------------------------------------------------------
    // Scene 2: Hammer the core with made-up histories
    // -------------------------------------------------------------------------
    const simActor   = K.actor(185, 235, "refresh", "simulator", { sub: "random + faults", tone: "you" });
    const tinyCard   = K.card(185, 495, "tiny limits", { sub: "4 rows per table", icon: "layers", tone: "warn", w: 225 });
    const core2      = K.card(555, 360, "core", { sub: "no disk · no network", icon: "brain", tone: "accent", w: 245 });

    const covWin     = K.window(1015, 200, "coverage gate", { w: 345, icon: "list" });
    const covR1      = covWin.row("calls & refusals",    { tone: "ok", meta: "hit > 0" });
    const covR2      = covWin.row("state transitions",   { tone: "ok", meta: "hit > 0" });
    const covR3      = covWin.row("290 / 290 behaviors", { tone: "ok", icon: "check", meta: "0 missed" });
    const covMark    = K.mark(covWin, "ok");

    const bfsCard    = K.card(1015, 430, "bounded search", { sub: "916,000 moves · 28 rules", icon: "search", tone: "accent", w: 345 });
    const bfsMark    = K.mark(bfsCard, "ok");
    const shrinkCard = K.card(1015, 580, "shrinker", { sub: "2,676 steps → 3 steps", icon: "split", tone: "you", w: 345 });

    const lSimCore   = K.link(simActor, core2, { tone: "you", from: "right", to: "left" });
    const lTinyCore  = K.link(tinyCard, core2, { tone: "warn", from: "right", to: "left" });
    const lCoreCov   = K.link(core2, covWin,   { tone: "ok", from: "right", to: "left" });
    const lCoreBfs   = K.link(core2, bfsCard,  { tone: "accent", from: "right", to: "left" });

    const s2All = [simActor, tinyCard, core2, covWin, covR1, covR2, covR3, covMark, bfsCard, bfsMark, shrinkCard, lSimCore, lTinyCore, lCoreCov, lCoreBfs];

    scene(2);
    K.hide(s1All, { dur: 0.25 });
    K.camera(null, { dur: 0 });
    K.appear([simActor, core2], { from: "fade", stagger: 0.2, at: V.at(2, 0) + 0.1 });
    K.draw(lSimCore, { at: V.word(2, 0, "feeds it") });
    K.flow(lSimCore, { tone: "you", dur: 0.9, at: "<0.2" });

    K.appear(tinyCard, { from: "left", at: V.at(2, 1) });
    K.draw(lTinyCore, { at: "<0.25" });
    K.pulse(tinyCard, { tone: "warn", at: V.word(2, 1, "fills up") });

    K.appear(covWin, { from: "right", at: V.at(2, 2) });
    K.draw(lCoreCov, { at: "<0.15" });
    K.appear([covR1, covR2, covR3], { from: "fade", stagger: 0.22, at: "<0.2" });
    K.appear(covMark, { from: "pop", at: V.word(2, 2, "hits zero") });

    K.appear(bfsCard, { from: "right", at: V.at(2, 3) });
    K.draw(lCoreBfs, { at: "<0.15" });
    K.appear(bfsMark, { from: "pop", at: V.word(2, 3, "twenty-eight rules") });
    K.pulse(bfsCard, { tone: "accent", at: "<" });

    K.appear(shrinkCard, { from: "below", at: V.at(2, 4) });
    K.glow(shrinkCard, { tone: "you", at: V.word(2, 4, "two or three steps") });

    // -------------------------------------------------------------------------
    // Scene 3: Crash a fake disk on every single write
    // -------------------------------------------------------------------------
    const rtWin     = K.window(640, 155, "engine runtime", { w: 460, icon: "process" });
    const rtR1      = rtWin.row("core  +  store  +  record  +  vault", { mono: true, tone: "accent" });
    const rtR2      = rtWin.row("same code in server and simulator", { icon: "check", tone: "ok" });

    const sysCard   = K.card(640, 335, "Sys interface", { sub: "disk · clock · entropy", icon: "plug", tone: "accent", w: 300 });
    const realDisk  = K.card(215, 550, "real disk", { sub: "production", icon: "database", w: 220 });
    const cacheCard = K.card(670, 540, "memory cache", { sub: "lost on power cut", icon: "bolt", tone: "warn", w: 255 });
    const durDisk   = K.card(1055, 540, "durable disk", { sub: "survives crash", icon: "database", tone: "ok", w: 245 });
    const simBox    = K.region({ x: 860, y: 554, w: 700, h: 208 }, "SimSys", { tone: "warn", icon: "machine", dashed: true });

    const lRtSys    = K.link(rtWin, sysCard,    { tone: "accent", from: "bottom", to: "top" });
    const lSysReal  = K.link(sysCard, realDisk, { tone: "muted", dashed: true, from: "left", to: "top" });
    const lSysCache = K.link(sysCard, cacheCard,{ tone: "warn", from: "bottom", to: "top" });
    const lCacheDur = K.link(cacheCard, durDisk,{ tone: "ok", from: "right", to: "left", label: "flush" });

    const crashBadge = K.badge(cacheCard, "13,063 crashes", { tone: "bad", side: "bottom", icon: "bolt" });
    const durMark    = K.mark(durDisk, "ok");
    const safeBadge  = K.badge(durDisk, "0 acknowledged lost", { tone: "ok", side: "bottom", icon: "check" });

    const s3All = [rtWin, rtR1, rtR2, sysCard, realDisk, cacheCard, durDisk, simBox, lRtSys, lSysReal, lSysCache, lCacheDur, crashBadge, durMark, safeBadge];

    scene(3);
    K.hide(s2All, { dur: 0.25 });
    K.camera(null, { dur: 0 });
    K.appear(rtWin, { from: "above", at: V.at(3, 0) + 0.1 });
    K.appear([rtR1, rtR2], { from: "fade", stagger: 0.25, at: "<0.25" });

    K.appear(sysCard, { from: "pop", at: V.at(3, 1) + 0.1 });
    K.draw(lRtSys, { at: "<0.2" });
    K.appear(realDisk, { from: "left", at: "<0.25" });
    K.draw(lSysReal, { at: "<0.15" });

    K.dim([realDisk, lSysReal], { to: 0.25, at: V.at(3, 2) });
    K.appear([simBox, cacheCard, durDisk], { from: "below", stagger: 0.18, at: V.at(3, 2) + 0.1 });
    K.draw([lSysCache, lCacheDur], { stagger: 0.25, at: "<0.2" });

    K.cut(lSysCache, { at: V.at(3, 3) + 0.2 });
    K.recolor(cacheCard, "bad", { at: "<0.1" });
    K.relabel(cacheCard, "unflushed wiped", { at: "<" });
    K.appear(crashBadge, { from: "pop", at: V.word(3, 3, "thirteen thousand") });

    K.glow(durDisk, { tone: "ok", at: V.at(3, 4) + 0.2 });
    K.appear([durMark, safeBadge], { from: "pop", at: V.word(3, 4, "nothing it acknowledged") });

    // -------------------------------------------------------------------------
    // Scene 4: Check that secrets never reach the disk
    // -------------------------------------------------------------------------
    const runA      = K.card(205, 225, "Run A", { sub: "Secret Alpha", icon: "key", tone: "you", w: 225 });
    const runB      = K.card(205, 495, "Run B", { sub: "Secret Omega", icon: "key", tone: "warn", w: 225 });
    const fmtBadge  = K.badge(runA, "JSON · base64 · names", { tone: "warn", side: "top", icon: "tag" });

    const scanCard  = K.card(620, 360, "on-write scanner", { sub: "1.65 GB scanned", icon: "eye", tone: "accent", w: 295 });
    const scanMark  = K.mark(scanCard, "ok");
    const leakBadge = K.badge(scanCard, "0 secret bytes written", { tone: "ok", side: "top", icon: "shield" });
    const b64Badge  = K.badge(scanCard, "caught unpadded base64", { tone: "ok", side: "bottom", icon: "check" });

    const recA      = K.card(1055, 225, "Record A", { sub: "on fake disk", icon: "file", tone: "ink", w: 230 });
    const recB      = K.card(1055, 495, "Record B", { sub: "on fake disk", icon: "file", tone: "ink", w: 230 });
    const recAMark  = K.mark(recA, "ok");
    const recBMark  = K.mark(recB, "ok");

    const lAScan    = K.link(runA, scanCard, { tone: "you",  from: "right", to: "left" });
    const lBScan    = K.link(runB, scanCard, { tone: "warn", from: "right", to: "left" });
    const lScanA    = K.link(scanCard, recA, { tone: "ok",   from: "right", to: "left" });
    const lScanB    = K.link(scanCard, recB, { tone: "ok",   from: "right", to: "left" });
    const lEqRec    = K.link(recA, recB,     { tone: "ok",   from: "bottom", to: "top", arrow: false });
    const eqText    = K.text(1015, 360, "identical bytes", { size: 16, color: "ok", weight: 600, anchor: "end" });

    const s4All = [runA, runB, fmtBadge, scanCard, scanMark, leakBadge, b64Badge, recA, recB, recAMark, recBMark, lAScan, lBScan, lScanA, lScanB, lEqRec, eqText];

    scene(4);
    K.hide(s3All, { dur: 0.25 });
    K.camera(null, { dur: 0 });
    K.appear([runA, runB], { from: "left", stagger: 0.35, at: V.at(4, 0) + 0.15 });
    K.appear(fmtBadge, { from: "pop", at: V.at(4, 1) + 0.15 });

    K.appear(scanCard, { from: "pop", at: V.at(4, 2) });
    K.draw([lAScan, lBScan], { stagger: 0.15, at: "<0.15" });
    K.flow([lAScan, lBScan], { tone: "accent", dur: 0.9, at: "<0.2" });
    K.appear([scanMark, leakBadge], { from: "pop", at: V.word(4, 2, "neither secret") });
    K.glow(scanCard, { tone: "ok", at: "<" });

    K.appear([recA, recB], { from: "right", stagger: 0.2, at: V.at(4, 3) });
    K.draw([lScanA, lScanB], { stagger: 0.1, at: "<0.1" });
    K.draw(lEqRec, { at: V.word(4, 3, "match identically") - 0.2 });
    K.appear([eqText, recAMark, recBMark], { from: "pop", at: V.word(4, 3, "match identically") });
    K.recolor([recA, recB], "ok", { at: "<" });

    K.appear(b64Badge, { from: "pop", at: V.at(4, 4) + 0.2 });
    K.pulse(b64Badge, { tone: "ok", at: "<0.2" });

    // -------------------------------------------------------------------------
    // Scene 5: Lock every check into the build
    // -------------------------------------------------------------------------
    const srcWin    = K.window(330, 240, "source check (37 files)", { w: 420, icon: "search" });
    const sR1       = srcWin.row("no swallowed errors",          { icon: "check", tone: "ok" });
    const sR2       = srcWin.row("no direct disk calls",         { icon: "check", tone: "ok" });
    const sR3       = srcWin.row("every test runs (43 / 43)",    { icon: "check", tone: "ok" });
    const srcMark   = K.mark(srcWin, "ok");

    const plantCard = K.card(330, 520, "planted faults", { sub: "65 bugs put in on purpose", icon: "bug", tone: "bad", w: 340 });
    const plantMark = K.mark(plantCard, "ok");

    const term      = K.terminal(945, 360, "tools/ci/check.sh engine", { w: 510 });
    const tCmd      = term.line("tools/ci/check.sh engine");
    const tOut1     = term.line("check-source    0 refused · 65/65 caught", { prompt: false, tone: "ok" });
    const tOut2     = term.line("test (prod)     288 passed", { prompt: false, tone: "ok" });
    const tOut3     = term.line("test (tiny)     288 passed", { prompt: false, tone: "ok" });
    const tOut4     = term.line("fuzz + OOM      all targets ok", { prompt: false, tone: "ok" });
    const tOut5     = term.line("sim + loop-sim  290/290 · 13k crashes", { prompt: false, tone: "ok" });
    const tOut6     = term.line("all checks passed", { prompt: false, tone: "ok" });
    const termMark  = K.mark(term, "ok");

    const lPlantSrc = K.link(plantCard, srcWin, { tone: "ok", from: "top", to: "bottom", label: "all 65 caught" });
    const lSrcTerm  = K.link(srcWin, term,      { tone: "accent", from: "right", to: "left" });

    scene(5);
    K.hide(s4All, { dur: 0.25 });
    K.camera(null, { dur: 0 });
    K.appear(srcWin, { from: "left", at: V.at(5, 0) + 0.15 });
    K.appear([sR1, sR2, sR3], { from: "fade", stagger: 0.35, at: V.at(5, 1) + 0.1 });
    K.appear(srcMark, { from: "pop", at: ">-0.1" });

    K.appear(plantCard, { from: "below", at: V.at(5, 2) + 0.1 });
    K.draw(lPlantSrc, { at: V.word(5, 2, "must catch") });
    K.recolor(plantCard, "ok", { at: ">-0.1" });
    K.appear(plantMark, { from: "pop", at: "<" });

    K.appear(term, { from: "right", at: V.at(5, 3) });
    K.draw(lSrcTerm, { at: "<0.1" });
    K.type(tCmd, { dur: 0.6, at: "<0.1" });
    K.appear([tOut1, tOut2, tOut3, tOut4, tOut5, tOut6], { from: "fade", stagger: 0.22, at: ">0.1" });
    K.appear(termMark, { from: "pop", at: ">-0.05" });
    K.glow(term, { tone: "ok", at: "<" });
  },
});
