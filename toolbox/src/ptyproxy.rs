//! `pty-proxy`: run the jailed tool on a pty of its own and sit between it
//! and the operator's terminal.
//!
//! The tool owns the whole screen once it starts, so the session card printed
//! before launch is gone the moment it paints. From this position the card
//! can be kept on the screen anyway: every byte in either direction passes
//! through here, so the card is painted into the top right corner after each
//! chunk of the tool's output, between two of its escape sequences, with the
//! cursor saved and restored around it. It takes no input. The first Enter
//! the operator sends the tool hides it, and a key brings it back.
//!
//! Nothing is emulated. The proxy tracks two facts about the tool's output:
//! where it stands in the escape-sequence grammar, which decides when the
//! card may be painted, and whether it switched to the alternate screen. By
//! default the card is shown there only, where a renderer owns every cell and
//! nothing scrolls into the scrollback. What the card covered is not known
//! here, so hiding it blanks those cells and makes the tool repaint by
//! resizing its pty one row down and back, which it sees as two SIGWINCH.
//!
//! The same position makes the proxy the one place where the tool's output
//! can be kept from speaking for the session. The runner, the dirty watcher
//! and the broker report the session to the terminal as `llm_custody_*` user
//! vars (OSC 1337 SetUserVar), written to the operator's terminal directly.
//! The tool writes to the same terminal through here, so a sequence of its
//! own that sets one of those vars is taken out of its output: a tab that
//! claims a pending request, or a state record naming another session, would
//! otherwise be the agent's to forge.
//!
//! The proxy also replaces what `timeout --foreground` did for the runner: it
//! is the foreground process of the operator's terminal and keeps the host
//! cwd, which is where terminals and multiplexers look when they open a new
//! pane, while the tool gets a session of its own on the inner pty.

use std::fs::{self, File};
use std::io::{self, IsTerminal, Read, Write};
use std::os::fd::{AsFd, AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use crate::util::{self, ctx, fail, usage_err, Result};

pub fn usage() {
    print!(
        "\
Usage: llm-custody pty-proxy [OPTION...] -- CMD [ARG...]

Run CMD on a pty of its own and pass everything between it and this terminal.
Started by the runner around the jailed tool; there is rarely a reason to
type it.

  --key NAME           the key that shows or hides the card, F1 to F12
                       (default: F3). CMD never receives it
  --card FILE          text of the card painted into the top right corner,
                       as written (colours included)
  --status LABEL=FILE  one more row under the card: LABEL and the first line
                       of FILE, read again while the card is shown. The row
                       is left out while that line is empty or 0. Repeatable
  --pinned             show the card whenever CMD is on the alternate screen,
                       without a key press

The card takes no input and hides itself on the first Enter sent to CMD.
The key shows it again, on either screen, or hides it. Without a
terminal on both stdin and stdout CMD is run directly.
"
    );
}

// Declared rather than pulled in from the libc crate, as in broker.rs: these
// are symbols of the C library std already links.
extern "C" {
    fn posix_openpt(flags: i32) -> i32;
    fn grantpt(fd: i32) -> i32;
    fn unlockpt(fd: i32) -> i32;
    fn ptsname_r(fd: i32, buf: *mut u8, len: usize) -> i32;
    fn ioctl(fd: i32, request: u64, ...) -> i32;
    fn tcgetattr(fd: i32, termios: *mut Termios) -> i32;
    fn tcsetattr(fd: i32, actions: i32, termios: *const Termios) -> i32;
    fn cfmakeraw(termios: *mut Termios);
    fn setsid() -> i32;
    fn signal(signum: i32, handler: usize) -> usize;
    fn kill(pid: i32, sig: i32) -> i32;
}

const O_RDWR: i32 = 0o2;
const O_NOCTTY: i32 = 0o400;
const TCSANOW: i32 = 0;
const TIOCSCTTY: u64 = 0x540E;
const TIOCGWINSZ: u64 = 0x5413;
const TIOCSWINSZ: u64 = 0x5414;
const SIGHUP: i32 = 1;
const SIGTERM: i32 = 15;
const SIGWINCH: i32 = 28;

/// `struct termios` as glibc and musl lay it out on Linux.
#[repr(C)]
#[derive(Clone, Copy)]
struct Termios {
    iflag: u32,
    oflag: u32,
    cflag: u32,
    lflag: u32,
    line: u8,
    cc: [u8; 32],
    ispeed: u32,
    ospeed: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Winsize {
    rows: u16,
    cols: u16,
    xpixel: u16,
    ypixel: u16,
}

/// The inner pty's master and the tool's pid, for the signal handlers. -1 and
/// 0 until the pty exists and the tool runs.
static MASTER_FD: AtomicI32 = AtomicI32::new(-1);
static CHILD_PID: AtomicI32 = AtomicI32::new(0);

fn winsize_of(fd: i32) -> Option<Winsize> {
    let mut ws = Winsize::default();
    let rc = unsafe { ioctl(fd, TIOCGWINSZ, &mut ws as *mut Winsize) };
    (rc == 0).then_some(ws)
}

fn set_winsize(fd: i32, ws: &Winsize) {
    unsafe { ioctl(fd, TIOCSWINSZ, ws as *const Winsize) };
}

/// The operator's terminal changed size: give the inner pty the same one. The
/// kernel then signals the tool. Two ioctls and nothing else, which is all a
/// signal handler may safely do.
extern "C" fn on_winch(_sig: i32) {
    let master = MASTER_FD.load(Ordering::Relaxed);
    if master < 0 {
        return;
    }
    let mut ws = Winsize::default();
    unsafe {
        if ioctl(0, TIOCGWINSZ, &mut ws as *mut Winsize) == 0 {
            ioctl(master, TIOCSWINSZ, &ws as *const Winsize);
        }
    }
}

/// The tool is the leader of its own session and process group, so a signal
/// meant to end the session is passed to that group; the proxy itself goes on
/// until the tool has exited and the terminal is restored.
extern "C" fn on_terminate(sig: i32) {
    let pid = CHILD_PID.load(Ordering::Relaxed);
    if pid > 0 {
        unsafe { kill(-pid, sig) };
    }
}

struct Options {
    card: Option<PathBuf>,
    status: Vec<(String, PathBuf)>,
    pinned: bool,
    /// Every sequence a terminal may send for the card key.
    keys: Vec<Vec<u8>>,
    command: Vec<String>,
}

fn parse(args: &[String]) -> Result<Options> {
    let mut o = Options {
        card: None,
        status: Vec::new(),
        pinned: false,
        keys: Vec::new(),
        command: Vec::new(),
    };
    let mut key = "F3";
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--key" => {
                i += 1;
                match args.get(i) {
                    Some(v) => key = v,
                    None => return usage_err("--key needs an argument"),
                }
            }
            "--card" => {
                i += 1;
                match args.get(i) {
                    Some(v) => o.card = Some(PathBuf::from(v)),
                    None => return usage_err("--card needs an argument"),
                }
            }
            "--status" => {
                i += 1;
                match args.get(i).and_then(|v| v.split_once('=')) {
                    Some((label, file)) if !label.is_empty() && !file.is_empty() => {
                        o.status.push((label.to_string(), PathBuf::from(file)));
                    }
                    _ => return usage_err("--status needs LABEL=FILE"),
                }
            }
            "--pinned" => o.pinned = true,
            "--" => {
                o.command = args[i + 1..].to_vec();
                break;
            }
            other => return usage_err(format!("pty-proxy: unknown argument: {other}")),
        }
        i += 1;
    }
    if o.command.is_empty() {
        return usage_err("pty-proxy needs a command after --");
    }
    o.keys = match function_key(key) {
        Some(keys) => keys,
        None => return usage_err(format!("--key takes F1 to F12, got: {key}")),
    };
    Ok(o)
}

/// Open a pty pair: the master, and the slave opened by its path.
fn open_pty() -> Result<(OwnedFd, File)> {
    let fd = unsafe { posix_openpt(O_RDWR | O_NOCTTY) };
    if fd < 0 {
        return ctx(Err(io::Error::last_os_error()), "opening a pty");
    }
    let master = unsafe { OwnedFd::from_raw_fd(fd) };
    let mut name = [0u8; 128];
    let ok = unsafe {
        grantpt(fd) == 0 && unlockpt(fd) == 0 && ptsname_r(fd, name.as_mut_ptr(), name.len()) == 0
    };
    if !ok {
        return ctx(Err(io::Error::last_os_error()), "setting up the pty");
    }
    let len = name.iter().position(|b| *b == 0).unwrap_or(name.len());
    let path = String::from_utf8_lossy(&name[..len]).into_owned();
    let slave = ctx(File::options().read(true).write(true).open(&path), &path)?;
    Ok((master, slave))
}

/// Puts the operator's terminal back the way it was found when dropped.
struct RawMode {
    saved: Termios,
}

impl RawMode {
    fn enter(saved: Termios) -> Self {
        let mut raw = saved;
        unsafe {
            cfmakeraw(&mut raw);
            tcsetattr(0, TCSANOW, &raw);
        }
        RawMode { saved }
    }
}

impl Drop for RawMode {
    fn drop(&mut self) {
        unsafe { tcsetattr(0, TCSANOW, &self.saved) };
    }
}

/// Where the tool's output stands in the escape-sequence grammar at the end of
/// a chunk. Only the distinctions that decide whether something else may be
/// written to the terminal right now.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Seq {
    Ground,
    Esc,
    /// ESC followed by intermediate bytes, as in a charset designation.
    EscInter,
    Csi,
    /// An OSC, DCS, APC, PM or SOS string, which runs to BEL or ESC \.
    Str,
    StrEsc,
}

/// How every sequence starts that the tool's output must not carry: an OSC
/// 1337 setting a user var of the `llm_custody_` namespace. Compared without
/// regard to case, so a terminal that is lenient about the key gains nothing.
const FORGED_HEAD: &[u8] = b"1337;SetUserVar=llm_custody_";

/// The most padding held back while a sequence is undecided: the ESC run of
/// the introducer, leading zeros of the number and the controls a terminal
/// skips. The head itself comes on top.
const HELD_MAX: usize = 64;

/// A byte a terminal's parser passes over inside an OSC string without ending
/// it, and between an ESC and the byte that completes the escape. A sequence
/// padded with these is the same sequence to the terminal, so the filter
/// holds them and keeps matching.
fn skipped(b: u8) -> bool {
    matches!(b, 0x00..=0x06 | 0x08..=0x17 | 0x19 | 0x1c..=0x1f | 0x7f)
}

/// Where the tool's output stands with regard to a forged user var.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Var {
    Pass,
    /// One or more ESC. A run of them still introduces an OSC, and tmux's
    /// passthrough doubles each ESC of what it wraps.
    Esc,
    /// 0xC2, the first byte of a C1 control written as UTF-8.
    C1,
    /// Past an OSC introducer, and everything so far matches the head.
    Head,
    /// Inside a forged sequence, up to what ends it.
    Drop,
    DropEsc,
    DropC1,
}

/// Takes the sequences that set a `llm_custody_*` user var out of the tool's
/// output. Only the start of such a sequence has to be kept from the
/// terminal: without its introducer the rest is text. So the filter holds
/// back an OSC introducer and what follows it for as long as that matches
/// the head, lets all of it go at the first byte that differs, and drops to
/// the end of the string once the whole head matched.
///
/// An introducer is taken wherever it stands, inside another string too.
/// That covers the copy tmux's passthrough carries (`ESC P tmux;` with every
/// ESC doubled) without following the wrapper, at any depth of nesting.
struct VarFilter {
    state: Var,
    held: Vec<u8>,
    /// Bytes of the head matched so far.
    matched: usize,
}

impl VarFilter {
    fn new() -> Self {
        VarFilter { state: Var::Pass, held: Vec::new(), matched: 0 }
    }

    fn head(&mut self) {
        self.state = Var::Head;
        self.matched = 0;
    }

    /// The held bytes were no forged sequence after all.
    fn release(&mut self, out: &mut Vec<u8>) {
        out.append(&mut self.held);
        self.state = Var::Pass;
    }

    /// A chunk of the tool's output as it may go to the terminal. Bytes that
    /// may start a forged sequence stay behind until the next chunk decides.
    fn feed(&mut self, chunk: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(chunk.len() + self.held.len());
        for &b in chunk {
            // A byte that ends one state can open another, so it is looked
            // at again until a state takes it.
            loop {
                match self.state {
                    Var::Pass => {
                        match b {
                            0x1b => {
                                self.held.push(b);
                                self.state = Var::Esc;
                            }
                            0xc2 => {
                                self.held.push(b);
                                self.state = Var::C1;
                            }
                            // The C1 introducer as a single byte, for a
                            // terminal that reads 8-bit controls.
                            0x9d => {
                                self.held.push(b);
                                self.head();
                            }
                            _ => out.push(b),
                        }
                        break;
                    }
                    Var::Esc => match b {
                        // BEL is acted on here and leaves the escape open,
                        // like the other controls.
                        _ if b == 0x1b || b == 0x07 || skipped(b) => {
                            self.held.push(b);
                            if self.held.len() > HELD_MAX {
                                out.push(self.held.remove(0));
                            }
                            break;
                        }
                        b']' => {
                            self.held.push(b);
                            self.head();
                            break;
                        }
                        _ => self.release(&mut out),
                    },
                    Var::C1 => match b {
                        0x9d => {
                            self.held.push(b);
                            self.head();
                            break;
                        }
                        _ => self.release(&mut out),
                    },
                    Var::Head => {
                        if (self.matched == 0 && b == b'0') || skipped(b) {
                            if self.held.len() < HELD_MAX {
                                self.held.push(b);
                            } else {
                                // More padding than can be held: nothing of
                                // the sequence reaches the terminal.
                                self.held.clear();
                                self.state = Var::Drop;
                            }
                            break;
                        }
                        if b.eq_ignore_ascii_case(&FORGED_HEAD[self.matched]) {
                            self.held.push(b);
                            self.matched += 1;
                            if self.matched == FORGED_HEAD.len() {
                                self.held.clear();
                                self.state = Var::Drop;
                            }
                            break;
                        }
                        self.release(&mut out);
                    }
                    Var::Drop => {
                        match b {
                            // BEL and ST end a string; CAN and SUB abort it,
                            // and a parser may act on what it has by then.
                            0x07 | 0x18 | 0x1a | 0x9c => self.state = Var::Pass,
                            0x1b => {
                                self.held.push(b);
                                self.state = Var::DropEsc;
                            }
                            0xc2 => self.state = Var::DropC1,
                            _ => {}
                        }
                        break;
                    }
                    Var::DropEsc => match b {
                        0x1b => {
                            if self.held.len() < HELD_MAX {
                                self.held.push(b);
                            }
                            break;
                        }
                        b'\\' => {
                            self.held.clear();
                            self.state = Var::Pass;
                            break;
                        }
                        // Any other escape ends the string as well. The ESC
                        // run belongs to what comes next, which may be the
                        // next forged sequence.
                        _ => self.state = Var::Esc,
                    },
                    Var::DropC1 => {
                        if b == 0x9c {
                            self.state = Var::Pass;
                            break;
                        }
                        self.state = Var::Drop;
                    }
                }
            }
        }
        out
    }

    /// What is still held when the tool's output ends.
    fn finish(&mut self) -> Vec<u8> {
        if self.state == Var::DropEsc {
            self.held.clear();
        }
        self.state = Var::Pass;
        std::mem::take(&mut self.held)
    }
}

/// What the proxy knows about the operator's terminal. One lock for the state
/// and for the right to write to the terminal.
struct Screen {
    /// Whether the tool's output last switched to the alternate screen.
    alt: bool,
    /// The end of the previous chunk, so a switch split across two reads is
    /// still seen.
    tail: Vec<u8>,
    seq: Seq,
    /// Continuation bytes the current UTF-8 character still needs.
    utf8_left: u8,
    /// The card is wanted while the tool is on the alternate screen.
    pinned: bool,
    /// The operator asked for it by key, so it is shown on the main screen
    /// as well.
    forced: bool,
    /// The card's lines as last read, and when: the status files are small
    /// but the card is painted after every chunk of output.
    lines: Vec<String>,
    lines_at: Option<Instant>,
    /// The cells the card was last painted on: rows, width and first column.
    /// None when the screen holds no card.
    painted: Option<(usize, usize, usize)>,
}

/// The private modes that select the alternate screen, with and without the
/// cursor save that 1049 adds.
const ALT_MODES: [&[u8]; 3] = [b"\x1b[?1049", b"\x1b[?1047", b"\x1b[?47"];

impl Screen {
    fn new(pinned: bool) -> Self {
        Screen {
            alt: false,
            tail: Vec::new(),
            seq: Seq::Ground,
            utf8_left: 0,
            pinned,
            forced: false,
            lines: Vec::new(),
            lines_at: None,
            painted: None,
        }
    }

    /// Follow the alternate-screen switches in a chunk of the tool's output.
    /// The last switch in the chunk decides.
    fn track(&mut self, chunk: &[u8]) {
        let mut hay = std::mem::take(&mut self.tail);
        hay.extend_from_slice(chunk);
        let mut last: Option<(usize, bool)> = None;
        for mode in ALT_MODES {
            let mut from = 0;
            while let Some(at) = find(&hay[from..], mode) {
                let end = from + at + mode.len();
                match hay.get(end) {
                    Some(b'h') => last = last.max(Some((end, true))),
                    Some(b'l') => last = last.max(Some((end, false))),
                    _ => {}
                }
                from = end;
            }
        }
        if let Some((_, alt)) = last {
            if alt != self.alt {
                // The terminal now shows the other screen, which holds no
                // card whatever was painted on the one left behind.
                self.painted = None;
            }
            self.alt = alt;
        }
        // Longest sequence minus one byte: enough for any of them to
        // complete in the next chunk.
        let keep = hay.len().min(8);
        self.tail = hay[hay.len() - keep..].to_vec();
    }

    /// Follow the tool's output through the escape-sequence grammar.
    fn scan(&mut self, chunk: &[u8]) {
        for &b in chunk {
            self.seq = match self.seq {
                Seq::Ground if self.utf8_left > 0 && (0x80..=0xbf).contains(&b) => {
                    self.utf8_left -= 1;
                    Seq::Ground
                }
                Seq::Ground => {
                    self.utf8_left = match b {
                        0xc0..=0xdf => 1,
                        0xe0..=0xef => 2,
                        0xf0..=0xf7 => 3,
                        _ => 0,
                    };
                    if b == 0x1b {
                        Seq::Esc
                    } else {
                        Seq::Ground
                    }
                }
                Seq::Esc => match b {
                    b'[' => Seq::Csi,
                    b']' | b'P' | b'^' | b'_' | b'X' => Seq::Str,
                    0x20..=0x2f => Seq::EscInter,
                    _ => Seq::Ground,
                },
                Seq::EscInter if (0x30..=0x7e).contains(&b) => Seq::Ground,
                Seq::EscInter => Seq::EscInter,
                Seq::Csi if (0x40..=0x7e).contains(&b) => Seq::Ground,
                Seq::Csi => Seq::Csi,
                Seq::Str | Seq::StrEsc if b == 0x1b => Seq::StrEsc,
                Seq::Str if b == 0x07 => Seq::Ground,
                Seq::StrEsc if b == b'\\' => Seq::Ground,
                Seq::Str | Seq::StrEsc => Seq::Str,
            };
        }
    }

    /// Whether the tool's output stopped between two sequences and two
    /// characters, the only place something else can be written without
    /// breaking either.
    fn at_rest(&self) -> bool {
        self.seq == Seq::Ground && self.utf8_left == 0
    }

    fn card_shown(&self) -> bool {
        self.pinned && (self.alt || self.forced)
    }

    fn hide(&mut self) {
        self.pinned = false;
        self.forced = false;
    }

    /// What has to be written to the terminal now for the card to be where
    /// it should be, as frames to show one after the other: the card itself
    /// while it is shown, blanks over it once it is not. A card that appears
    /// or goes slides in from the right edge or back out to it, which takes
    /// several frames; a card that is merely kept up takes one. The flag
    /// says the tool has to repaint what the blanks replaced. Nothing while
    /// the tool is in the middle of a sequence; the next call makes up for
    /// it.
    fn overlay(&mut self, opts: &Options) -> (Vec<Vec<u8>>, bool) {
        if !self.at_rest() {
            return (Vec::new(), false);
        }
        if !self.card_shown() {
            let Some(cells) = self.painted.take() else {
                return (Vec::new(), false);
            };
            let mut frames: Vec<Vec<u8>> = slide_widths(cells.1)
                .into_iter()
                .rev()
                .skip(1)
                .map(|w| [blank(cells), paint(&self.lines, narrowed(cells, w))].concat())
                .collect();
            frames.push(blank(cells));
            return (frames, true);
        }
        if self.lines_at.is_none_or(|at| at.elapsed() >= Duration::from_secs(1)) {
            self.lines = card_lines(opts);
            self.lines_at = Some(Instant::now());
        }
        let Some(cells) = card_cells(&self.lines) else {
            return (Vec::new(), false);
        };
        // A card that lost a row (a status count went back to zero) uncovers
        // cells only the tool can fill again.
        let mut uncovered = false;
        let frames = match self.painted {
            None => slide_widths(cells.1)
                .into_iter()
                .map(|w| paint(&self.lines, narrowed(cells, w)))
                .collect(),
            // A card that moved or shrank leaves its old cells behind.
            Some(old) if old != cells => {
                uncovered = old.0 > cells.0;
                vec![[blank(old), paint(&self.lines, cells)].concat()]
            }
            Some(_) => vec![paint(&self.lines, cells)],
        };
        self.painted = Some(cells);
        (frames, uncovered)
    }
}

/// How many frames a card takes to slide in or out, and how long each one
/// stays. Short enough that the tool's output, which waits meanwhile, is not
/// seen to stall.
const SLIDE_STEPS: usize = 8;
const SLIDE_PAUSE: Duration = Duration::from_millis(14);

/// The widths a card of `width` cells passes through while it slides in, the
/// full width last.
fn slide_widths(width: usize) -> Vec<usize> {
    let mut widths: Vec<usize> =
        (1..=SLIDE_STEPS).map(|step| width * step / SLIDE_STEPS).filter(|w| *w > 0).collect();
    widths.dedup();
    widths
}

/// The cells of a card cut to its first `width` columns and kept against the
/// same right edge: what is seen of it part of the way through a slide.
fn narrowed((rows, full, col): (usize, usize, usize), width: usize) -> (usize, usize, usize) {
    (rows, width, col + full - width)
}

/// Write frames to the terminal one after the other.
fn play(frames: impl IntoIterator<Item = Vec<u8>>) {
    for (i, frame) in frames.into_iter().enumerate() {
        if i > 0 {
            thread::sleep(SLIDE_PAUSE);
        }
        write_tty(&frame);
    }
}

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

/// Every sequence a terminal may send for the function key `name` (`F1` to
/// `F12`, either case), None for anything else. Function keys are the same on
/// every keyboard layout, but not in every terminal mode:
///
/// * F1 to F4 are SS3 P to S by default and CSI 11 ~ to CSI 14 ~ in the older
///   numbering some terminals keep;
/// * F5 to F12 are CSI 15 ~ to CSI 24 ~, the numbering skipping 16 and 22;
/// * the kitty keyboard protocol, which a tool may turn on, sends F1, F2 and
///   F4 as CSI P, Q and S, keeps the number for the rest, and adds a modifier
///   field when NumLock (129), CapsLock (65) or both (193) are on.
///
/// A key held with Shift, Alt or Ctrl carries another modifier value and is
/// left for the tool.
fn function_key(name: &str) -> Option<Vec<Vec<u8>>> {
    const NUMBERS: [u8; 12] = [11, 12, 13, 14, 15, 17, 18, 19, 20, 21, 23, 24];
    const LOCKS: [u8; 3] = [129, 65, 193];
    let n: usize = name.strip_prefix(['F', 'f'])?.parse().ok()?;
    if !(1..=12).contains(&n) || name.len() > 3 || name[1..].starts_with(['0', '+']) {
        return None;
    }
    let number = NUMBERS[n - 1];
    let mut keys = vec![format!("\x1b[{number}~")];
    keys.extend(LOCKS.iter().map(|m| format!("\x1b[{number};{m}~")));
    if n <= 4 {
        let letter = char::from(b"PQRS"[n - 1]);
        keys.push(format!("\x1bO{letter}"));
        // CSI R is how a terminal answers a cursor position query, so the
        // protocol leaves F3 on its number.
        if n != 3 {
            keys.push(format!("\x1b[{letter}"));
            keys.extend(LOCKS.iter().map(|m| format!("\x1b[1;{m}{letter}")));
        }
    }
    Some(keys.into_iter().map(String::into_bytes).collect())
}

/// Where the card key sits in a chunk of input, and how long it is.
fn info_key(chunk: &[u8], keys: &[Vec<u8>]) -> Option<(usize, usize)> {
    keys.iter().filter_map(|k| find(chunk, k).map(|at| (at, k.len()))).min()
}

/// Whether a chunk of input carries an Enter: the control byte, or the form
/// the kitty keyboard protocol gives it when a tool asks for every key as a
/// sequence.
fn has_enter(chunk: &[u8]) -> bool {
    chunk.contains(&b'\r') || chunk.contains(&b'\n') || find(chunk, b"\x1b[13u").is_some()
}

fn write_tty(bytes: &[u8]) {
    if bytes.is_empty() {
        return;
    }
    let mut out = io::stdout().lock();
    let _ = out.write_all(bytes);
    let _ = out.flush();
}

/// The first line of a status file, None when there is nothing to report:
/// no file, an empty line, or a count of zero. A status row is a call for
/// the operator's attention, and a card that always carries the rows gives
/// a zero the same place as a waiting request.
fn status_value(file: &Path) -> Option<String> {
    let content = fs::read_to_string(file).unwrap_or_default();
    match content.lines().next().map(str::trim) {
        Some(line) if !line.is_empty() && line != "0" => Some(line.to_string()),
        _ => None,
    }
}

/// The card as it is painted: the runner's card with a row per status file
/// that has something to report, added inside its frame. The runner's card
/// ends in the frame's bottom line, so the added rows go in above that line
/// and take their left edge from it, colour included.
fn card_lines(opts: &Options) -> Vec<String> {
    let mut lines: Vec<String> = Vec::new();
    if let Some(card) = &opts.card {
        let text = fs::read_to_string(card).unwrap_or_default();
        lines.extend(text.lines().map(str::to_string));
    }
    let bottom = lines.pop_if(|last| last.contains("└─"));
    let edge = bottom.as_ref().map_or(" ".to_string(), |b| b.replace("└─", "│"));
    for (label, file) in &opts.status {
        if let Some(value) = status_value(file) {
            lines.push(format!("{edge} {label:<9} {value}"));
        }
    }
    lines.extend(bottom);
    lines
}

/// How many cells a line takes once its colour sequences are left out.
fn visible_width(line: &str) -> usize {
    fit(line, usize::MAX).1
}

/// `line` cut to `width` cells, with what it took. Escape sequences take no
/// cell and are all kept, the ones past the cut too, so a colour that was
/// switched on is still switched off.
fn fit(line: &str, width: usize) -> (String, usize) {
    let mut out = String::new();
    let mut taken = 0;
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' {
            out.push(c);
            if chars.peek() == Some(&'[') {
                for n in chars.by_ref() {
                    out.push(n);
                    if n != '[' && ('\x40'..='\x7e').contains(&n) {
                        break;
                    }
                }
            }
            continue;
        }
        if taken < width {
            out.push(c);
            taken += 1;
        }
    }
    (out, taken)
}

/// The cells a card of these lines takes against the top right corner of the
/// operator's terminal: rows, width and first column. A line wider than the
/// terminal is cut. None on a terminal too short to give the rows away.
fn card_cells(lines: &[String]) -> Option<(usize, usize, usize)> {
    let ws = winsize_of(0)?;
    let (cols, rows) = (usize::from(ws.cols), usize::from(ws.rows));
    let widest = lines.iter().map(|l| visible_width(l)).max()?;
    if cols == 0 || rows < lines.len() + 4 {
        return None;
    }
    // One cell of margin on each side of the text, where there is room.
    let width = (widest + 2).min(cols);
    Some((lines.len(), width, cols - width + 1))
}

/// What fills a row from the end of its text to the right edge of the card.
/// The frame's top and bottom lines are drawn on as a rule, the top one after
/// a gap that sets it off from the title; every other row gets blanks. The
/// rule is dim when the card is coloured at all.
fn fill(line: &str, cells: usize) -> String {
    let gap = if line.contains("┌─") {
        1
    } else if line.contains("└─") {
        0
    } else {
        return " ".repeat(cells);
    };
    let gap = gap.min(cells);
    let rule = "─".repeat(cells - gap);
    if line.contains('\x1b') {
        format!("{:gap$}\x1b[2m{rule}\x1b[0m", "")
    } else {
        format!("{:gap$}{rule}", "")
    }
}

/// Paint `lines` on `cells`. The cursor and the attributes the tool left are
/// saved and restored around it. Every row is filled to the full width, so
/// the card is a solid block over whatever the tool drew there.
fn paint(lines: &[String], (_, width, col): (usize, usize, usize)) -> Vec<u8> {
    let mut out = b"\x1b7".to_vec();
    for (i, line) in lines.iter().enumerate() {
        let (text, taken) = fit(line, width.saturating_sub(1));
        let rest = fill(line, width - 1 - taken.min(width - 1));
        let row = format!("\x1b[{};{col}H\x1b[0m {text}\x1b[0m{rest}", i + 1);
        out.extend_from_slice(row.as_bytes());
    }
    out.extend_from_slice(b"\x1b[0m\x1b8");
    out
}

/// Blank the cells a card was painted on.
fn blank((rows, width, col): (usize, usize, usize)) -> Vec<u8> {
    let mut out = b"\x1b7".to_vec();
    for row in 1..=rows {
        out.extend_from_slice(format!("\x1b[{row};{col}H\x1b[0m{:width$}", "").as_bytes());
    }
    out.extend_from_slice(b"\x1b[0m\x1b8");
    out
}

/// A tool repaints when its size changes, so it is told about two changes
/// that end at the real size.
fn force_repaint(master: i32) {
    if let Some(real) = winsize_of(0) {
        let mut shrunk = real;
        shrunk.rows = real.rows.saturating_sub(1).max(1);
        set_winsize(master, &shrunk);
        thread::sleep(Duration::from_millis(60));
        set_winsize(master, &real);
    }
}

/// Bring the terminal in line with the card's state, outside of any output
/// of the tool.
fn refresh(screen: &mut Screen, opts: &Options, master: i32) {
    let (frames, repaint) = screen.overlay(opts);
    play(frames);
    if repaint {
        force_repaint(master);
    }
}

fn exit_code(status: std::process::ExitStatus) -> i32 {
    status.code().or_else(|| status.signal().map(|s| 128 + s)).unwrap_or(util::EXIT_ERROR)
}

pub fn run(args: &[String]) -> Result<()> {
    let opts = parse(args)?;
    let exe = Path::new(&opts.command[0]).to_path_buf();
    let rest = opts.command[1..].to_vec();

    if !io::stdin().is_terminal() || !io::stdout().is_terminal() {
        return util::exec_argv(&exe, &rest);
    }

    let mut saved: Termios = unsafe { std::mem::zeroed() };
    if unsafe { tcgetattr(0, &mut saved) } != 0 {
        return ctx(Err(io::Error::last_os_error()), "reading the terminal settings");
    }

    let (master, slave) = open_pty()?;
    let master_fd = master.as_raw_fd();
    // The tool starts with the settings and size the operator's terminal has.
    unsafe { tcsetattr(slave.as_raw_fd(), TCSANOW, &saved) };
    if let Some(ws) = winsize_of(0) {
        set_winsize(master_fd, &ws);
    }

    let mut cmd = Command::new(&exe);
    cmd.args(&rest).stdin(Stdio::from(slave.try_clone()?)).stdout(Stdio::from(slave.try_clone()?));
    // A stderr the operator sent somewhere else stays where it was sent.
    if io::stderr().is_terminal() {
        cmd.stderr(Stdio::from(slave.try_clone()?));
    }
    // std has the slave on fd 0 by the time this runs. A session of its own
    // with the inner pty as controlling terminal: job control, SIGWINCH and
    // /dev/tty inside the tool all refer to the inner pty from here on.
    unsafe {
        cmd.pre_exec(|| {
            if setsid() < 0 || ioctl(0, TIOCSCTTY, 0) < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = ctx(cmd.spawn(), format!("running {}", exe.display()))?;
    drop(slave);

    MASTER_FD.store(master_fd, Ordering::Relaxed);
    CHILD_PID.store(child.id() as i32, Ordering::Relaxed);
    unsafe {
        signal(SIGWINCH, on_winch as extern "C" fn(i32) as usize);
        signal(SIGTERM, on_terminate as extern "C" fn(i32) as usize);
        signal(SIGHUP, on_terminate as extern "C" fn(i32) as usize);
    }

    let raw = RawMode::enter(saved);
    let opts = Arc::new(opts);
    let screen = Arc::new(Mutex::new(Screen::new(opts.pinned)));
    let drained = Arc::new(AtomicBool::new(false));

    // Tool to terminal, with the card over it and without the user vars
    // that are not the tool's to set.
    let mut from_tool = File::from(master.try_clone()?);
    let out_screen = Arc::clone(&screen);
    let out_opts = Arc::clone(&opts);
    let out_drained = Arc::clone(&drained);
    thread::spawn(move || {
        let mut buf = [0u8; 8192];
        let mut vars = VarFilter::new();
        loop {
            match from_tool.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    // The screen follows what the terminal gets, which is
                    // the output after the filter.
                    let mut bytes = vars.feed(&buf[..n]);
                    let mut screen = out_screen.lock().unwrap();
                    screen.track(&bytes);
                    screen.scan(&bytes);
                    // One write for the chunk and the card over it, so the
                    // terminal never shows the corner without it.
                    let (frames, repaint) = screen.overlay(&out_opts);
                    let mut frames = frames.into_iter();
                    bytes.extend_from_slice(&frames.next().unwrap_or_default());
                    play(std::iter::once(bytes).chain(frames));
                    if repaint {
                        force_repaint(from_tool.as_raw_fd());
                    }
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                // EIO: the last process holding the inner pty is gone.
                Err(_) => break,
            }
        }
        let held = vars.finish();
        if !held.is_empty() {
            let _screen = out_screen.lock().unwrap();
            write_tty(&held);
        }
        out_drained.store(true, Ordering::Relaxed);
    });

    // The card again every two seconds: its counts change while the tool is
    // silent, a repaint by the tool may have gone over it, and a change of
    // state that found the tool in the middle of a sequence is still owed.
    let tick_screen = Arc::clone(&screen);
    let tick_opts = Arc::clone(&opts);
    thread::spawn(move || loop {
        thread::sleep(Duration::from_secs(2));
        refresh(&mut tick_screen.lock().unwrap(), &tick_opts, master_fd);
    });

    // Terminal to tool. The info key is taken out; an Enter goes through and
    // hides the card on its way.
    let mut to_tool = File::from(master);
    let mut input = File::from(io::stdin().as_fd().try_clone_to_owned()?);
    let in_screen = Arc::clone(&screen);
    let in_opts = Arc::clone(&opts);
    thread::spawn(move || {
        let mut buf = [0u8; 4096];
        loop {
            let n = match input.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => n,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            };
            let chunk = &buf[..n];
            let key = info_key(chunk, &in_opts.keys);
            let passed = match key {
                Some((at, len)) => [&chunk[..at], &chunk[at + len..]].concat(),
                None => chunk.to_vec(),
            };
            if to_tool.write_all(&passed).is_err() {
                break;
            }
            let enter = has_enter(&passed);
            if key.is_none() && !enter {
                continue;
            }
            let mut screen = in_screen.lock().unwrap();
            if key.is_some() && !screen.card_shown() {
                screen.pinned = true;
                screen.forced = true;
            } else if screen.card_shown() {
                screen.hide();
            }
            refresh(&mut screen, &in_opts, to_tool.as_raw_fd());
        }
    });

    let status = child.wait();
    // The tool's last output may still be in the pty. A process the tool left
    // behind can hold the pty open for good, so the wait for it is bounded.
    for _ in 0..30 {
        if drained.load(Ordering::Relaxed) {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    // A card left on the main screen would stay in what the operator scrolls
    // back through.
    if let Ok(mut screen) = screen.try_lock() {
        if let Some(cells) = screen.painted.take().filter(|_| !screen.alt) {
            write_tty(&blank(cells));
        }
    }
    drop(raw);
    match status {
        Ok(status) => std::process::exit(exit_code(status)),
        Err(e) => fail(format!("waiting for {}: {e}", exe.display())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn screen() -> Screen {
        Screen::new(false)
    }

    #[test]
    fn the_last_switch_in_a_chunk_decides() {
        let mut s = screen();
        s.track(b"a\x1b[?1049hb\x1b[?1049lc\x1b[?1049h");
        assert!(s.alt);
        s.track(b"text\x1b[?1049l");
        assert!(!s.alt);
    }

    #[test]
    fn a_switch_split_across_two_reads_is_seen() {
        let mut s = screen();
        s.track(b"paint\x1b[?10");
        assert!(!s.alt);
        s.track(b"49h more");
        assert!(s.alt);
    }

    #[test]
    fn other_private_modes_are_not_a_switch() {
        let mut s = screen();
        s.track(b"\x1b[?25l\x1b[?2004h\x1b[?471h");
        assert!(!s.alt);
    }

    #[test]
    fn output_is_at_rest_only_between_sequences_and_characters() {
        let mut s = screen();
        for (chunk, rest) in [
            (&b"plain"[..], true),
            (b"\x1b", false),
            (b"[38;5", false),
            (b";1m", true),
            (b"\x1b]0;title", false),
            (b" more\x07", true),
            (b"\x1bPdata\x1b", false),
            (b"\\", true),
            (b"\x1b(", false),
            (b"B", true),
            (b"\xe2\x96", false),
            (b"\xa5", true),
        ] {
            s.scan(chunk);
            assert_eq!(s.at_rest(), rest, "after {chunk:?}");
        }
    }

    /// The output of a filter fed these chunks one after the other.
    fn filtered(chunks: &[&[u8]]) -> Vec<u8> {
        let mut f = VarFilter::new();
        let mut out: Vec<u8> = chunks.iter().flat_map(|c| f.feed(c)).collect();
        out.extend(f.finish());
        out
    }

    #[test]
    fn a_forged_user_var_is_taken_out_whatever_ends_it() {
        for end in [&b"\x07"[..], b"\x1b\\", b"\x18", b"\xc2\x9c"] {
            let chunk = [&b"a\x1b]1337;SetUserVar=llm_custody_requests=MQ=="[..], end, b"b"].concat();
            assert_eq!(filtered(&[&chunk[..]]), b"ab", "{end:?}");
        }
        // Another escape ends the string too, and is itself kept.
        assert_eq!(filtered(&[b"\x1b]1337;SetUserVar=llm_custody_x=1\x1b[31mred"]), b"\x1b[31mred");
        // So does the introducer of the next forged one.
        assert_eq!(
            filtered(&[b"\x1b]1337;SetUserVar=llm_custody_a=1\x1b\x1b]1337;SetUserVar=llm_custody_b=2\x07z"]),
            b"z"
        );
    }

    #[test]
    fn a_forged_user_var_split_across_reads_is_taken_out() {
        let mut f = VarFilter::new();
        assert_eq!(f.feed(b"a\x1b]1337;SetUser"), b"a");
        assert_eq!(f.feed(b"Var=llm_custody_state=cGlk"), b"");
        assert_eq!(f.feed(b"PTE=\x07b"), b"b");
        assert_eq!(filtered(&[b"a\x1b", b"]13", b"37;SetUserVar=llm_cust", b"ody_jail=eA==\x1b", b"\\b"]), b"ab");
    }

    #[test]
    fn every_spelling_of_the_introducer_and_the_head_is_caught() {
        for forged in [
            &b"\x1b]001337;SetUserVar=llm_custody_x=1\x07"[..],
            b"\x1b]1337;setuservar=LLM_CUSTODY_x=1\x07",
            b"\x1b\x1b]1337;SetUserVar=llm_custody_x=1\x07",
            b"\xc2\x9d1337;SetUserVar=llm_custody_x=1\xc2\x9c",
            b"\x9d1337;SetUserVar=llm_custody_x=1\x9c",
            // Padded with bytes the terminal passes over.
            b"\x1b]1\x00337;SetUserVar=llm_custody_x=1\x07",
            b"\x1b]1337;SetUserVar=llm_\x0f\x7fcustody_x=1\x07",
            b"\x1b\x00]1337;SetUserVar=llm_custody_x=1\x07",
            b"\x1b\x07\x7f]1337;SetUserVar=llm_custody_x=1\x07",
        ] {
            assert_eq!(filtered(&[forged]), b"", "{forged:?}");
            let bytes: Vec<&[u8]> = forged.chunks(1).collect();
            assert_eq!(filtered(&bytes), b"", "{forged:?} in single bytes");
        }
    }

    #[test]
    fn padding_past_what_can_be_held_does_not_free_the_sequence() {
        let tail = &b"1337;SetUserVar=llm_custody_x=1\x07z"[..];
        for pad in [b'0', 0x00] {
            let chunk = [&b"\x1b]"[..], &[pad; 200], tail].concat();
            assert_eq!(filtered(&[&chunk[..]]), b"z", "{pad:#x} in the string");
        }
        // Before the introducer is complete the oldest bytes go out, the
        // `]` that would complete it never does.
        let chunk = [&b"\x1b"[..], &[0u8; 200], b"]", tail].concat();
        let out = filtered(&[&chunk[..]]);
        assert!(!out.contains(&b']'), "{out:?}");
        assert!(out.ends_with(b"z"));
    }

    #[test]
    fn a_forged_user_var_inside_a_tmux_passthrough_is_taken_out() {
        let empty = b"\x1bPtmux;\x1b\\";
        assert_eq!(
            filtered(&[b"\x1bPtmux;\x1b\x1b]1337;SetUserVar=llm_custody_jail=eA==\x07\x1b\\"]),
            empty
        );
        assert_eq!(
            filtered(&[b"\x1bPtmux;\x1b\x1b]1337;SetUserVar=llm_custody_jail=eA==\x1b\x1b\\\x1b\\"]),
            empty
        );
    }

    #[test]
    fn everything_else_passes_the_filter_unchanged() {
        for chunk in [
            &b"plain \x1b[31mred\x1b[0m text"[..],
            b"\x1b]0;title\x07",
            b"\x1b]1337;SetUserVar=alert_state=ZG9uZQ==\x07",
            b"\x1b]1337;SetUserVar=llm_custodyX=MQ==\x07",
            b"\x1b]1337;File=name=eA==:AAAA\x07",
            b"\x1b]52;c;aGk=\x1b\\",
            b"\x1bPtmux;\x1b\x1b]52;c;aGk=\x07\x1b\\",
            b"\x1b\x00[0m \x1b]0\x01;title\x07",
            "caf\u{e9} \u{a0}\u{25a5} \u{201d}".as_bytes(),
        ] {
            assert_eq!(filtered(&[chunk]), chunk, "{chunk:?}");
            // The same, one byte per read.
            let bytes: Vec<&[u8]> = chunk.chunks(1).collect();
            assert_eq!(filtered(&bytes), chunk, "{chunk:?} in single bytes");
        }
    }

    #[test]
    fn a_possible_introducer_waits_for_the_next_read() {
        let mut f = VarFilter::new();
        assert_eq!(f.feed(b"x\x1b"), b"x");
        assert_eq!(f.feed(b"[0m"), b"\x1b[0m");
        assert_eq!(f.feed(b"y\x1b"), b"y");
        assert_eq!(f.finish(), b"\x1b");
    }

    #[test]
    fn a_pinned_card_waits_for_the_alternate_screen() {
        let mut s = Screen::new(true);
        assert!(!s.card_shown());
        s.track(b"\x1b[?1049h");
        assert!(s.card_shown());
        s.track(b"\x1b[?1049l");
        assert!(!s.card_shown());
        s.forced = true;
        assert!(s.card_shown());
        s.hide();
        s.track(b"\x1b[?1049h");
        assert!(!s.card_shown());
    }

    #[test]
    fn a_screen_switch_forgets_what_was_painted_on_the_other_one() {
        let mut s = Screen::new(true);
        s.track(b"\x1b[?1049h");
        s.painted = Some((3, 20, 61));
        s.track(b"\x1b[?1049l");
        assert_eq!(s.painted, None);
    }

    #[test]
    fn colour_sequences_take_no_cell_and_survive_a_cut() {
        let line = "\x1b[2m│\x1b[0m mode \x1b[31mfull\x1b[0m";
        assert_eq!(visible_width(line), 11);
        let (cut, taken) = fit(line, 8);
        assert_eq!(taken, 8);
        assert_eq!(cut, "\x1b[2m│\x1b[0m mode \x1b[31mf\x1b[0m");
    }

    #[test]
    fn every_painted_row_is_as_wide_as_the_card() {
        let lines = vec!["\x1b[32mab\x1b[0m".to_string(), "abcdef".to_string()];
        let out = String::from_utf8(paint(&lines, (2, 8, 73))).unwrap();
        assert!(out.contains("\x1b[1;73H\x1b[0m \x1b[32mab\x1b[0m\x1b[0m     \x1b[2;73H"));
        assert!(out.contains("\x1b[2;73H\x1b[0m abcdef\x1b[0m \x1b[0m\x1b8"));
    }

    #[test]
    fn a_slide_grows_to_the_full_width_against_one_right_edge() {
        let widths = slide_widths(50);
        assert_eq!(widths.len(), SLIDE_STEPS);
        assert!(widths.windows(2).all(|w| w[0] < w[1]));
        assert_eq!(widths.last(), Some(&50));
        // Narrower than the number of steps: no empty and no repeated frame.
        assert_eq!(slide_widths(3), [1, 2, 3]);
        for w in widths {
            let (rows, width, col) = narrowed((5, 50, 51), w);
            assert_eq!((rows, col + width), (5, 101));
        }
    }

    #[test]
    fn the_frame_runs_on_to_the_right_edge() {
        let lines = vec![
            "\x1b[2m┌─\x1b[0m pi".to_string(),
            "\x1b[2m│\x1b[0m mode".to_string(),
            "\x1b[2m└─\x1b[0m".to_string(),
        ];
        let out = String::from_utf8(paint(&lines, (3, 12, 69))).unwrap();
        assert!(out.contains("┌─\x1b[0m pi\x1b[0m \x1b[2m─────\x1b[0m\x1b[2;69H"));
        assert!(out.contains("│\x1b[0m mode\x1b[0m     \x1b[3;69H"));
        assert!(out.contains("└─\x1b[0m\x1b[0m\x1b[2m─────────\x1b[0m\x1b[0m\x1b8"));
        // An uncoloured card gets an uncoloured rule.
        assert_eq!(fill("└─", 3), "───");
        assert_eq!(fill("┌─ pi", 3), " ──");
    }

    #[test]
    fn no_card_and_no_status_is_no_lines() {
        let args: Vec<String> = ["--", "x"].iter().map(|s| s.to_string()).collect();
        assert!(card_lines(&parse(&args).unwrap()).is_empty());
    }

    #[test]
    fn added_rows_go_inside_the_frame_of_the_card() {
        let dir = std::env::temp_dir().join(format!("ptyproxy-card-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let card = dir.join("card");
        fs::write(&card, "\x1b[2m┌─\x1b[0m title\n\x1b[2m│\x1b[0m mode x\n\x1b[2m└─\x1b[0m\n").unwrap();
        fs::write(dir.join("dirty"), "3\n").unwrap();
        let args: Vec<String> = [
            "--card",
            card.to_str().unwrap(),
            "--status",
            &format!("unsynced={}", dir.join("dirty").display()),
            "--",
            "x",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();

        let lines = card_lines(&parse(&args).unwrap());
        fs::remove_dir_all(&dir).unwrap();

        assert_eq!(lines.len(), 4);
        assert_eq!(lines[2], "\x1b[2m│\x1b[0m unsynced  3");
        assert_eq!(lines[3], "\x1b[2m└─\x1b[0m");
    }

    #[test]
    fn a_status_with_nothing_to_report_has_no_row() {
        let dir = std::env::temp_dir().join(format!("ptyproxy-zero-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("zero"), "0\n").unwrap();
        fs::write(dir.join("empty"), "").unwrap();
        fs::write(dir.join("two"), "2\n").unwrap();
        assert_eq!(status_value(&dir.join("zero")), None);
        assert_eq!(status_value(&dir.join("empty")), None);
        assert_eq!(status_value(&dir.join("missing")), None);
        assert_eq!(status_value(&dir.join("two")), Some("2".to_string()));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn the_card_key_is_found_in_every_encoding() {
        let f3 = function_key("F3").unwrap();
        assert_eq!(info_key(b"x\x1bOR", &f3), Some((1, 3)));
        assert_eq!(info_key(b"\x1b[13~", &f3), Some((0, 5)));
        assert_eq!(info_key(b"\x1b[13;129~", &f3), Some((0, 9)));
        // F2 and F4 in both modes, Shift+F3, and Enter under the kitty protocol.
        assert_eq!(info_key(b"\x1bOQ\x1bOS\x1b[12~\x1b[14~", &f3), None);
        assert_eq!(info_key(b"\x1b[13;2~", &f3), None);
        assert_eq!(info_key(b"\x1b[13u", &f3), None);
        assert_eq!(info_key(b"\x1b[R\x1b[1;129R", &f3), None);
        assert_eq!(info_key(b"plain typing", &f3), None);

        let f1 = function_key("f1").unwrap();
        for seq in [&b"\x1bOP"[..], b"\x1b[11~", b"\x1b[P", b"\x1b[1;129P"] {
            assert_eq!(info_key(seq, &f1), Some((0, seq.len())), "{seq:?}");
        }
        let f12 = function_key("F12").unwrap();
        assert_eq!(info_key(b"\x1b[24~", &f12), Some((0, 5)));
        assert_eq!(info_key(b"\x1b[24;193~", &f12), Some((0, 9)));
        assert_eq!(info_key(b"\x1b[23~", &f12), None);
    }

    #[test]
    fn only_f1_to_f12_name_a_card_key() {
        for name in ["F0", "F13", "F", "F03", "F+3", "G3", "3", "", "F1x", "Ctrl+]"] {
            assert!(function_key(name).is_none(), "{name}");
        }
        let args = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(parse(&args(&["--key", "F13", "--", "x"])).is_err());
        assert_eq!(parse(&args(&["--", "x"])).unwrap().keys, function_key("F3").unwrap());
    }

    #[test]
    fn enter_is_seen_in_both_encodings_and_f3_is_not_one() {
        assert!(has_enter(b"ls\r"));
        assert!(has_enter(b"\x1b[13u"));
        assert!(!has_enter(b"typing"));
        assert!(!has_enter(b"\x1b[13~"));
    }

    #[test]
    fn status_needs_a_label_and_a_file() {
        let args = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(parse(&args(&["--status", "nofile", "--", "true"])).is_err());
        assert!(parse(&args(&["--card", "c"])).is_err());
        let o = parse(&args(&["--status", "unsynced=/r/dirty", "--", "sh", "-c", "x"])).unwrap();
        assert_eq!(o.status[0].0, "unsynced");
        assert_eq!(o.command, ["sh", "-c", "x"]);
    }
}
