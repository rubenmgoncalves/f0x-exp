use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

static RUNNING: AtomicBool = AtomicBool::new(true);

unsafe extern "C" {
    fn signal(sig: i32, handler: extern "C" fn(i32)) -> usize;
}

extern "C" fn handle_stop(_sig: i32) {
    RUNNING.store(false, Ordering::SeqCst);
}

#[derive(Clone, Copy, Default)]
struct CpuTicks {
    busy: u64,
    total: u64,
}

struct PhysicalCore {
    id: usize,
    cpus: Vec<usize>,
    epp_files: Vec<File>,
    orig_epps: Vec<String>,
    current_epp: u8,
    last_boost: Instant,
    smoothed_util: f32,
}

#[derive(Clone, Copy)]
struct Config {
    interval_ms: u64,
    hold_ms: u64,
    busy_thresh: f32,
    warm_thresh: f32,
    epp_boost_ac: u8,
    epp_warm_ac: u8,
    epp_idle_ac: u8,
    epp_boost_bat: u8,
    epp_warm_bat: u8,
    epp_idle_bat: u8,
    verbose: bool,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            interval_ms: 20,
            hold_ms: 160,
            busy_thresh: 0.35,
            warm_thresh: 0.12,
            epp_boost_ac: 0,      // Max HWP responsiveness on active physical core
            epp_warm_ac: 96,      // Moderate load
            epp_idle_ac: 192,     // balance_power on idle cores (saves package TDP for hot cores)
            epp_boost_bat: 32,    // Snappy boost on battery without full burn
            epp_warm_bat: 128,    // balance_performance
            epp_idle_bat: 224,    // Aggressive idle savings on battery
            verbose: false,
        }
    }
}

fn is_ac_online() -> bool {
    let Ok(entries) = fs::read_dir("/sys/class/power_supply") else {
        return true;
    };
    let mut saw_mains = false;
    for entry in entries.flatten() {
        let p = entry.path();
        if let Ok(t) = fs::read_to_string(p.join("type")) {
            if t.trim() == "Mains" {
                saw_mains = true;
                if let Ok(on) = fs::read_to_string(p.join("online")) {
                    if on.trim() == "1" {
                        return true;
                    }
                }
            }
        }
    }
    !saw_mains
}

fn discover_physical_cores() -> Result<Vec<PhysicalCore>, String> {
    let mut groups: BTreeMap<Vec<usize>, Vec<usize>> = BTreeMap::new();
    let entries = fs::read_dir("/sys/devices/system/cpu")
        .map_err(|e| format!("failed to read /sys/devices/system/cpu: {e}"))?;

    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(s) = name.to_str() else { continue };
        let Some(rest) = s.strip_prefix("cpu") else { continue };
        let Ok(cpu_id) = rest.parse::<usize>() else { continue };

        let sib_path = entry.path().join("topology/thread_siblings_list");
        let mut siblings = Vec::new();
        if let Ok(raw) = fs::read_to_string(&sib_path) {
            for part in raw.trim().split(',') {
                if let Some((a, b)) = part.split_once('-') {
                    if let (Ok(sa), Ok(sb)) = (a.parse::<usize>(), b.parse::<usize>()) {
                        for x in sa..=sb {
                            siblings.push(x);
                        }
                    }
                } else if let Ok(x) = part.parse::<usize>() {
                    siblings.push(x);
                }
            }
        }
        if siblings.is_empty() {
            siblings.push(cpu_id);
        }
        siblings.sort_unstable();
        siblings.dedup();
        groups.entry(siblings.clone()).or_insert(siblings);
    }

    let now = Instant::now();
    let mut cores = Vec::new();
    for (idx, (_key, cpus)) in groups.into_iter().enumerate() {
        let mut epp_files = Vec::with_capacity(cpus.len());
        let mut orig_epps = Vec::with_capacity(cpus.len());
        for &c in &cpus {
            let path = PathBuf::from(format!(
                "/sys/devices/system/cpu/cpu{c}/cpufreq/energy_performance_preference"
            ));
            let orig = fs::read_to_string(&path)
                .map_err(|e| format!("cannot read {}: {e}", path.display()))?
                .trim()
                .to_string();
            let file = OpenOptions::new()
                .write(true)
                .open(&path)
                .map_err(|e| format!("cannot open {} for write: {e} (is 0664 EPP delegation active?)", path.display()))?;
            orig_epps.push(orig);
            epp_files.push(file);
        }
        cores.push(PhysicalCore {
            id: idx,
            cpus,
            epp_files,
            orig_epps,
            current_epp: 255, // force initial sync
            last_boost: now - Duration::from_secs(10),
            smoothed_util: 0.0,
        });
    }
    Ok(cores)
}

fn read_proc_stat(file: &mut File, buf: &mut String, out: &mut [CpuTicks]) {
    buf.clear();
    let _ = file.seek(SeekFrom::Start(0));
    if file.read_to_string(buf).is_err() {
        return;
    }
    for line in buf.lines() {
        let Some(rest) = line.strip_prefix("cpu") else { continue };
        let mut parts = rest.split_whitespace();
        let Some(id_str) = parts.next() else { continue };
        let Ok(id) = id_str.parse::<usize>() else { continue };
        if id >= out.len() {
            continue;
        }
        let mut vals = [0u64; 10];
        for (i, tok) in parts.take(10).enumerate() {
            vals[i] = tok.parse::<u64>().unwrap_or(0);
        }
        // user(0) nice(1) system(2) idle(3) iowait(4) irq(5) softirq(6) steal(7)
        let idle = vals[3] + vals[4];
        let busy = vals[0] + vals[1] + vals[2] + vals[5] + vals[6] + vals[7];
        out[id] = CpuTicks {
            busy,
            total: busy + idle,
        };
    }
}

fn write_core_epp(core: &mut PhysicalCore, epp: u8) {
    if core.current_epp == epp {
        return;
    }
    let s = format!("{epp}\n");
    let bytes = s.as_bytes();
    for f in &mut core.epp_files {
        let _ = f.seek(SeekFrom::Start(0));
        let _ = f.write_all(bytes);
    }
    core.current_epp = epp;
}

fn restore_cores(cores: &mut [PhysicalCore]) {
    for core in cores {
        for (f, orig) in core.epp_files.iter_mut().zip(core.orig_epps.iter()) {
            let _ = f.seek(SeekFrom::Start(0));
            let _ = f.write_all(format!("{orig}\n").as_bytes());
        }
    }
}

fn main() {
    let mut cfg = Config::default();
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--interval-ms" => cfg.interval_ms = args.next().and_then(|v| v.parse().ok()).unwrap_or(20),
            "--hold-ms" => cfg.hold_ms = args.next().and_then(|v| v.parse().ok()).unwrap_or(160),
            "--busy-thresh" => cfg.busy_thresh = args.next().and_then(|v| v.parse().ok()).unwrap_or(0.35),
            "--verbose" | "-v" => cfg.verbose = true,
            "--help" | "-h" => {
                println!("Usage: f0x-epp-boost [--interval-ms 20] [--hold-ms 160] [--busy-thresh 0.35] [-v]");
                return;
            }
            _ => {}
        }
    }

    unsafe {
        signal(2, handle_stop);  // SIGINT
        signal(15, handle_stop); // SIGTERM
    }

    let mut cores = match discover_physical_cores() {
        Ok(c) if !c.is_empty() => c,
        Ok(_) => {
            eprintln!("[epp-boost] No CPU cores found.");
            std::process::exit(1);
        }
        Err(e) => {
            eprintln!("[epp-boost] {e}");
            std::process::exit(1);
        }
    };

    let max_cpu = cores.iter().flat_map(|c| c.cpus.iter()).copied().max().unwrap_or(0) + 1;
    let mut stat_file = File::open("/proc/stat").expect("open /proc/stat");
    let mut buf = String::with_capacity(4096);
    let mut prev = vec![CpuTicks::default(); max_cpu];
    let mut curr = vec![CpuTicks::default(); max_cpu];
    read_proc_stat(&mut stat_file, &mut buf, &mut prev);

    eprintln!(
        "[epp-boost] Active across {} physical cores ({} logical CPUs), tick={}ms, hold={}ms, ac={}",
        cores.len(),
        max_cpu,
        cfg.interval_ms,
        cfg.hold_ms,
        is_ac_online()
    );
    for c in &cores {
        eprintln!("  core {} -> CPUs {:?} (orig={:?})", c.id, c.cpus, c.orig_epps);
    }

    let sleep_dur = Duration::from_millis(cfg.interval_ms);
    let hold_dur = Duration::from_millis(cfg.hold_ms);
    let mut ac_online = is_ac_online();
    let mut last_ac_check = Instant::now();
    let mut last_log = Instant::now();
    let mut transitions: u64 = 0;

    while RUNNING.load(Ordering::Relaxed) {
        std::thread::sleep(sleep_dur);
        let now = Instant::now();
        if now.duration_since(last_ac_check) >= Duration::from_secs(5) {
            ac_online = is_ac_online();
            last_ac_check = now;
        }

        read_proc_stat(&mut stat_file, &mut buf, &mut curr);

        let (epp_boost, epp_warm, epp_idle) = if ac_online {
            (cfg.epp_boost_ac, cfg.epp_warm_ac, cfg.epp_idle_ac)
        } else {
            (cfg.epp_boost_bat, cfg.epp_warm_bat, cfg.epp_idle_bat)
        };

        for core in &mut cores {
            // Take peak sibling utilization on this physical core so single-threaded
            // bursts on one SMT sibling still trigger immediate full boost.
            let mut peak_util = 0.0f32;
            for &cpu in &core.cpus {
                let dt = curr[cpu].total.saturating_sub(prev[cpu].total);
                let db = curr[cpu].busy.saturating_sub(prev[cpu].busy);
                if dt > 0 {
                    let u = db as f32 / dt as f32;
                    if u > peak_util {
                        peak_util = u;
                    }
                }
            }
            // Fast attack (instant up), gentle exponential decay down
            if peak_util > core.smoothed_util {
                core.smoothed_util = peak_util;
            } else {
                core.smoothed_util = core.smoothed_util * 0.65 + peak_util * 0.35;
            }

            let target = if peak_util >= cfg.busy_thresh || core.smoothed_util >= cfg.busy_thresh {
                core.last_boost = now;
                epp_boost
            } else if now.duration_since(core.last_boost) < hold_dur {
                epp_boost
            } else if core.smoothed_util >= cfg.warm_thresh {
                epp_warm
            } else {
                epp_idle
            };

            if target != core.current_epp {
                transitions += 1;
                write_core_epp(core, target);
            }
        }

        prev.copy_from_slice(&curr);

        if cfg.verbose && now.duration_since(last_log) >= Duration::from_secs(1) {
            let summary: Vec<String> = cores
                .iter()
                .map(|c| format!("C{}:{:3.0}%->epp={}", c.id, c.smoothed_util * 100.0, c.current_epp))
                .collect();
            eprintln!("[epp-boost] {} (transitions={})", summary.join(" | "), transitions);
            last_log = now;
        }
    }

    restore_cores(&mut cores);
    eprintln!("[epp-boost] Restored original per-CPU EPP values cleanly (total transitions={transitions}).");
}
