# System Freeze Diagnosis & Monitoring Setup

## Incidents

Three freezes, three different causes. Do not assume the next one matches the last.

| Date | Cause | Confirmed? |
|---|---|---|
| 2026-03-30 | suspected i915 GPU hang | never confirmed |
| 2026-08-10 | memory exhaustion (Claude Code, 11.6 GB) | confirmed |
| 2026-11-17 | NVMe thermal stall | confirmed |

Jump to: [first](#freeze-symptoms-2026-03-30) · [second](#second-incident-2026-08-10--different-cause-memory-exhaustion) · [third](#third-incident-2026-11-17--different-cause-again-nvme-thermal-stall) · [what to collect next time](#when-the-next-freeze-happens)

## System Info

*(as recorded at the 2026-03-30 incident; kernel and browser have moved on since)*

- **Machine**: Lenovo laptop (Alder Lake-P)
- **GPU**: Intel Iris Xe Graphics (i915 driver)
- **Kernel**: 6.19.9-arch1-1
- **Compositor**: sway 1.11 (stock, not swayfx)
- **RAM**: 32GB + 4GB zram swap
- **Browser**: Zen Browser 1.19.3b (Firefox-based)

## Freeze Symptoms (2026-03-30)

- Screen frozen on last frame
- TTY switching (Ctrl+Alt+F2) did not work
- SSH not available (sshd was disabled)
- Had to hard power-off

## What the Logs Show

### Previous boot journal (`journalctl -b -1`)
- Journal ends abruptly at ~17:22 on Mar 30 with rslsync spam
- **No OOM killer triggered**
- **No GPU error logged**
- **No segfault, watchdog, or lockup message**
- System just stopped writing logs — consistent with a hard lockup

### Previous boot errors (`journalctl -b -1 -p err..alert`)
- CPU topology firmware bugs (cosmetic, Alder Lake known issue)
- `xhci_hcd` PCI post-resume error -19 (USB controller via dock)
- `igb enp85s0: PCIe link lost` (Thunderbolt NIC disconnected)
- `magicmouse: unable to request touch data` (Bluetooth device)
- USB audio freq errors (USB DAC/headset)
- **No i915/GPU errors logged**

### Coredumps
- `slurp` segfaulted on Mar 25 (screenshot tool)
- `pipewire` segfaulted on Mar 13
- No compositor or browser coredumps

## Diagnosis

### Most likely cause: **i915 GPU hang**

Evidence:
1. **Silent hard lockup** — no error in journal before it stops. i915 GPU hangs are notorious for freezing the entire system (including disk I/O) with no log entry because the GPU hang blocks everything before the kernel can write to the journal.
2. **TTY switching failed** — rules out a simple compositor crash. Points to kernel/GPU level issue.
3. **Intel Alder Lake + kernel 6.19** — i915 driver bugs on Alder Lake are well-documented, particularly with multi-monitor setups.
4. **Multi-monitor setup** — config shows HDMI-A-1 (3440x1440), eDP-1, DP-3, DP-4 (scaled 1.5x). The boot log shows `[ENCODER:510:DDI B/PHY B] unusable PPS, disabling eDP` which means display port initialization issues.
5. **Browser GPU acceleration** — Zen (Firefox-based) uses WebRender with GPU acceleration on Wayland. Heavy GPU workloads from the browser can trigger i915 hangs.

### Less likely but possible
- **OOM** — 32GB RAM + 4GB zram makes this unlikely, but with many Zen tabs + containers it's possible. No earlyoom installed to catch it.
- **USB/Thunderbolt dock issues** — xhci and PCIe errors in boot log suggest dock instability. USB controller errors can cascade.

### Ruled out
- **Package mismatch** — sway 1.11 (stock) is running, wlroots0.19 matches. swayfx-debug is a leftover debug symbols package (harmless).
- **NVIDIA** — No NVIDIA GPU. linux-firmware-nvidia is just a dependency of linux-firmware.

## What Was Missing (Pre-Freeze)

| Protection | Status | Impact |
|---|---|---|
| Persistent journal | Partially working (dir exists, config commented out) | Logs survived but may be incomplete |
| SysRq | Value=16 (sync only) | Could not use REISUB for clean reboot |
| SSH | Installed but disabled | No remote diagnosis possible |
| earlyoom | Not installed | No OOM protection |

## Applied Status (verified 2026-08-10)

| # | Item | Status |
|---|---|---|
| 1 | Full SysRq (`kernel.sysrq=1`) | **Applied** — `/etc/sysctl.d/99-sysrq.conf`, live |
| 2 | Persistent journal | **Applied** — `/var/log/journal` exists, 5 boots retained |
| 3 | sshd enabled | **Applied** — enabled + active |
| 4 | earlyoom installed + enabled | **Applied** — enabled + active, tuned config |
| 5 | i915 kernel params | **Won't apply** — invalid/redundant on kernel 7.1, see below |
| 6 | GPU health monitoring | Informational only, nothing to install |
| 7 | Remove `swayfx-debug` | **Done** — package no longer present |
| — | Memory pressure sysctls | **Applied** — `99-memory-pressure.conf` |
| — | 16 GB btrfs disk swapfile | **Applied** — priority 10 behind zram's 100 |
| — | zram tier-1 swap | **Running, now tracked** — see gap note below |
| — | Zen `user.js` (disables GPU accel) | **Linked, pending Zen restart** — see caveat below |

### Gap found: zram was untracked

`/etc/systemd/zram-generator.conf` was a hand-written bare `[zram0]` stanza that
**no package owned** (`pacman -Qo` reports no owner) and that this repo did not
track. Every actual value — 4 GiB size, zstd compression, swap priority 100 —
came from an unstated default.

That made it the weakest link in the memory setup: a fresh machine running
`install-sway-arch.sh` would have got the 16 GB swapfile at priority 10 and **no
zram at all**, silently losing tier 1. earlyoom's `-s` thresholds are
percentages of total swap, so they would also have shifted meaning.

Now captured in `system/systemd/zram-generator.conf` with every value explicit,
and the install script installs the `zram-generator` package and deploys it.

### Caveat on the Zen `user.js`

`zen/user.js` disables hardware acceleration outright
(`layers.acceleration.disabled`, `gfx.webrender.software`,
`media.hardware-video-decoding.enabled=false`). It was written as a mitigation
for the *GPU-hang* theory. It is now linked into the profile but has not taken
effect — `prefs.js` still predates it, so it applies on the next Zen restart.

Reconsider before keeping it. Software WebRender and software video decoding
push work onto the CPU and **increase** memory use, which is the opposite of
what the confirmed 2026-08-10 failure mode needs. There is still no logged
evidence of a GPU hang on any boot. Unless the March 30 lockup recurs, removing
this file is probably the better trade.

## Monitoring & Prevention Setup

### 1. Enable full SysRq (allows REISUB recovery)

```bash
echo 'kernel.sysrq = 1' | sudo tee /etc/sysctl.d/99-sysrq.conf
sudo sysctl -w kernel.sysrq=1
```

When frozen, hold **Alt + SysRq (PrintScreen)** and slowly press: **R E I S U B**

### 2. Ensure persistent journal logging

```bash
sudo sed -i 's/^#\?Storage=.*/Storage=persistent/' /etc/systemd/journald.conf
sudo systemctl restart systemd-journald
```

### 3. Enable SSH for remote diagnosis

```bash
sudo systemctl enable --now sshd
```

Find your IP: `ip -4 addr show | grep inet`
From another device: `ssh dcruza@<IP>`

### 4. Install and enable earlyoom

```bash
sudo pacman -S earlyoom
sudo systemctl enable --now earlyoom
```

### 5. i915 GPU hang mitigation — NOT NEEDED, do not apply as written

The original advice here was `i915.enable_hangcheck=1 i915.reset=3`. Checked
against kernel 7.1.3 on 2026-08-10, both parts are wrong or redundant:

```console
$ modinfo -p i915 | grep -E '^(reset|enable_hangcheck):'
reset:Attempt GPU resets (0=disabled, 1=full gpu reset, 2=engine reset [default]) (uint)
enable_hangcheck:Periodically check GPU activity for detecting hangs. ... (default: true) (bool)
```

- `enable_hangcheck=1` is a **no-op** — it already defaults to true.
- `reset=3` is **not a valid value** in this kernel. Only 0, 1 and 2 are
  documented, and the default (2, engine reset) is already the most capable
  option. Passing 3 sets an undefined mode.

So there is nothing to add to the cmdline. Current `/proc/cmdline` carries no
i915 parameters, which is correct. Leave it that way unless a *confirmed* GPU
hang appears in the journal (`GPU HANG`, `drm ... reset`), which has not
happened on any boot so far.

To test if Zen browser GPU acceleration is the trigger:
1. Open Zen → Settings → search "hardware acceleration" → disable it
2. Use for a few days and see if freezes stop
3. If they stop, re-enable and try with `MOZ_DISABLE_WAYLAND_PROXY=1` in your env instead

### 6. Monitor GPU health

```bash
# Watch for i915 errors in real time
sudo journalctl -f -k | grep -i 'i915\|drm\|gpu'

# Check GPU frequency throttling
sudo cat /sys/kernel/debug/dri/0/i915_frequency_info
```

### 7. Clean up leftover packages

```bash
# swayfx-debug is an orphaned debug symbols package from old swayfx install
sudo pacman -Rns swayfx-debug
```

## Second Incident (2026-08-10) — Different Cause: Memory Exhaustion

This one was **not** a GPU hang, and it corrects an assumption made above.

### What happened

| Time | Event |
|---|---|
| ~08:10 | A Claude Code session starts in a tmux pane |
| 13:53:39 | pipewire starts erroring (`snd_pcm_avail after recover: Broken pipe`) — first sign of stalling |
| 13:53:46 | Kernel OOM-kills a Zen content process (`Isolated Web Co`, 1.7 GB) |
| 13:54:41 | Kernel OOM-kills the real offender: 11.5 GB anon RSS |
| ~13:55 | System recovers on its own — **no reboot needed** |

The offender was `comm=2.1.224`, i.e. Claude Code, which execs a version-named
binary at `~/.local/share/claude/versions/<ver>`. systemd's accounting:

```
tmux-spawn-01319161-...scope: Consumed 7min 42s CPU over 5h 44min wall clock,
11.6G memory peak, 163M memory swap peak.
```

Why the whole desktop stalled rather than just that process dying: zram was
completely exhausted (`Free swap = 236kB` of 4 GB) with only ~112 MB free in the
Normal zone. Everything was in direct reclaim, thrashing on compressed swap —
and zram decompression competes for the very CPUs needed to stay responsive.
Memory pressure confirmed it: `full avg300=3.38%`.

### Corrections to the March 30 analysis above

- **"OOM — 32GB RAM + 4GB zram makes this unlikely"** — disproven. 32 GB is no
  protection against a single process leaking to 11.6 GB, and 4 GB of zram is a
  cliff, not a cushion.
- **"earlyoom — Not installed"** — it was installed at some point after that
  writeup, but left **disabled and inactive**, so it never ran. The install
  script had `systemctl enable --now earlyoom` added but never executed.
- The two incidents are genuinely distinct: March 30 was a hard lockup (journal
  stopped abruptly, hard power-off required); Aug 10 logged everything and
  self-recovered. Don't assume a future freeze is i915 just because one was.

### Distinguishing the two on the next freeze

- **Journal ends abruptly, no OOM lines, hard power-off needed** → GPU/kernel lockup
- **`Out of memory: Killed process` present, machine recovers, uptime unbroken** → memory exhaustion

### Fixes applied

1. `system/default/earlyoom` — tuned thresholds (`-m 10,5 -s 20,8`),
   `--sort-by-rss`, `--prefer` for known ballooners, `--avoid` for session
   infrastructure. `--sort-by-rss` matters: Firefox/Zen sets
   `oom_score_adj=200` on content processes, so the default score-based
   selection killed a 1.7 GB browser tab as collateral while the actual 11.6 GB
   offender kept growing.
2. `system/sysctl.d/99-memory-pressure.conf` — `watermark_scale_factor=125` so
   reclaim starts with real runway instead of at the cliff edge.
3. `system/setup-swapfile.sh` — 16 GB btrfs swapfile at priority 10 behind zram
   (priority 100), giving earlyoom time to act before exhaustion.

## Third Incident (2026-11-17) — Different Cause Again: NVMe Thermal Stall

Third freeze, third distinct cause. The drive stopped completing writes.

### What happened

| Time | Event |
|---|---|
| 07:52 | `pacman -Syu` — kernel 7.2.2 → 7.3.4, wireplumber 0.5.16 → 0.5.19. Machine kept running the old kernel for 9 more hours |
| 16:57:54 | First `nvme nvme0: ... (Write) QID 3 timeout, aborting` (256 KB write) |
| ~16:56–17:00 | Writeback stalls. `dockerd:1562016 has been waiting for writeback completion` escalates 133s → 199s → 269s → 301s |
| 17:00:31 | `systemd-journald: Under memory pressure, flushing caches` — dirty pages cannot drain |
| 17:00:57 | Seven more write timeouts across QID 3 and 4, then `timeout, reset controller`. Controller re-initialises |
| 17:07:59 | Last journal entry. No shutdown sequence — hard freeze, forced power-off |
| 17:10:09 | Next boot |

### Evidence: the drive's own counters

`sudo smartctl -a /dev/nvme0` on a Crucial `CT1000P2SSD8`, firmware `P2CR048`
(warning threshold 70 °C, critical 85 °C):

```
SMART overall-health self-assessment test result: FAILED!
- temperature is above or below threshold
Critical Warning:                   0x02
```

That `FAILED!` is alarming until you read the reason. `0x02` is the temperature
bit, and **only** the temperature bit.

| Counter | Value | Reading |
|---|---|---|
| Media and Data Integrity Errors | **0** | no data damage |
| Available Spare | 100% (threshold 5%) | untouched |
| Percentage Used | 1% | 24.1 TB written, barely worn |
| Warning Comp. Temperature Time | **48 min** | it has been cooking |
| Critical Comp. Temperature Time | 0 | never hit 85 °C composite |
| Thermal Temp. 1 Total Time | **17,338 s (4.8 h)** | self-throttling to survive |
| Thermal Temp. 2 Total Time | 846 s | deeper throttle |
| Unsafe Shutdowns | 92 | over 1,178 power cycles / 8,765 hours |

**The drive is healthy. It overheated, throttled itself to low power states,
and writes then exceeded the kernel's 30,000 ms `io_timeout`.**

`Error Information Log Entries: 3,387` looks alarming too and is not — all of
them are "Invalid Field in Command", i.e. the kernel and smartctl probing
optional features this drive does not implement. Not I/O errors.

### Confirmed by diffing the counters, not by reading them once

The SMART thermal counters are **lifetime totals with no timestamps**, so a
single read cannot prove when the heat happened. Two reads can. Taken 17:23:50
and 18:05:23 on 2026-11-17, with a forced reboot at 17:56:55 in between:

| Counter | 17:23 | 18:05 | Delta |
|---|---|---|---|
| Warning Comp. Temperature Time | 48 min | 75 min | **+27 min** |
| Thermal Temp. 2 Total Time | 846 s | 2,765 s | **+1,919 s** |
| Thermal Temp. 2 Transition Count | 1 | 1 | +0 |
| Thermal Temp. 1 Total Time | 17,338 s | 17,338 s | +0 |
| Critical Warning | 0x02 | 0x00 | cleared |
| Unsafe Shutdowns | 92 | 93 | +1 (the forced reboot) |

From the first read to the reboot is 1,985 s. The drive accumulated 1,919 s of
its deepest throttle state in that window — **97% of it** — and the machine was
subjectively "very sluggish" for exactly that period. After the reboot it sits
at 58 °C, below its 70 °C warning threshold, so essentially none of that can
have accrued afterwards.

**Note the transition counts did not move.** `Thermal Temp. 2 Total Time` is a
running total that accumulates continuously while the drive is over threshold;
it is not a per-episode timer. Do not try to match its value against the
duration of a single incident — that reasoning is invalid, and it produced a
convincing-looking false match during this investigation.

### What this means for the causal chain

Deep thermal throttling alone produces **sluggishness, not timeouts**. The
drive spent 97% of the post-reboot window in TMT2 and logged zero NVMe
timeouts. The freeze needed both:

1. **Thermal throttling** — the necessary condition, and chronic on this
   machine whenever it runs hot.
2. **Sustained heavy write load** — Docker container churn, `rslsync`, and a
   nine-hour working session on top.

Together they push write completion past the kernel's 30,000 ms `io_timeout`,
which triggers the aborts and the controller reset. That is why stopping
`rslsync` gave immediate relief: it removed the write load, not the heat. It is
also why this was the first such freeze on a drive already a year into service
— it needed both conditions at once.

### Ruled out

| Suspect | Evidence against |
|---|---|
| Filesystem | 0 btrfs errors in the entire previous boot |
| Disk full | 277 GB of 931 GB used; metadata 10.7 GB of 14 GB |
| Out of memory | last OOM kills were Nov 2 and Nov 5, not that day |
| Suspend/resume | last suspend was Nov 9 |
| That morning's `-Syu` | ran 07:52, nine hours earlier |

### Why it was running that hot

Found after the reboot, while the machine was still at 93–100 °C:

- **`platform_profile` was `performance`**, which raises the sustained power
  limit, and nothing persisted a choice at boot. Measured under `balanced`
  after the reboot, the enforced sustained limit is **20 W** — see the RAPL
  correction below.
- **`tlp` was hung in D state** since boot, blocked >368 s mid-`tlp init start`,
  holding `/run/tlp/lock_tlp`, so it never finished applying power settings.
  Cleared by the reboot; `tlp` is `active` since.
- **A udev worker spinning at 99.5% CPU** on the dock's Intel I210 NIC
  (`0000:55:00.0`, `igb`). It survived systemd's SIGKILL and burned a full core
  for the whole session. `irq/124-pciehp` was blocked >368 s alongside it.
- 21 concurrent `claude --resume` sessions. Load average peaked at 42.8 — with
  the CPU 55% idle, i.e. almost entirely D-state tasks waiting on the disk.
- `rslsync` holding 3.0 GB RSS and generating steady background writes.

### thermald is not a usable mitigation on this machine

```
[/sys/devices/platform/thinkpad_acpi/dytc_lapmode] present: Thermald can't run on this platform
Unsupported cpu model or platform
```

It installs, enables, starts, and immediately exits 0. This is deliberate:
Lenovo's DYTC owns thermal control on ThinkPads, so `platform_profile` is the
knob, not thermald. Installed then disabled again on 2026-11-17.

### Reproduced live, before the second freeze

The same state recurred within 30 minutes of rebooting, which is what makes the
diagnosis solid rather than circumstantial:

| Signal | Value | Meaning |
|---|---|---|
| PSI `io some` avg10 | **81.6%** | two-thirds-plus of the time something is stalled on I/O |
| PSI `cpu some` avg10 | **0.00%** | CPU was never the bottleneck |
| writes in flight | 589 (0 reads) | queued, not completing |
| avg write latency | **~1,027 ms** | 318,880,659 ms over 310,292 writes. Should be <1 ms |
| throughput | ~0 | nothing was hammering the disk; the disk had stopped |

`INFO: task irq/124-pciehp:150 blocked for more than 368 seconds` and the same
for both `tlp` PIDs, then `Future hung task reports are suppressed`.

Stopping `rslsync` took `io some` avg10 from 81.6% to 47.1% and freed 3 GB, but
left every D-state task wedged. Partial relief, not a fix.

### RAPL correction — read the MMIO domain, not the MSR one

During the incident I read `intel-rapl:0` (the MSR domain) and found
`long_term: 64 W` against `max: 28 W`, and called a 64 W sustained limit on a
28 W-rated chip the dominant cause. **That was wrong, on two counts.**

| Domain | long_term | What it is |
|---|---|---|
| `intel-rapl:0` (MSR) | 64 W | the i7-1260P's **Maximum Turbo Power**, a spec ceiling |
| `intel-rapl-mmio:0` | **20 W** | the **enforced sustained limit**, set by DYTC |

The i7-1260P's documented figures are Processor Base Power 28 W, Maximum Turbo
Power 64 W, Minimum Assured Power **20 W**. So the 64 W reading is the chip's
own turbo ceiling, not an over-set limit, and the 20 W that `balanced` produces
is exactly its Minimum Assured Power — the profile is working.

On this platform, always check `intel-rapl-mmio:0`:

```bash
awk '{printf "%.0f W\n", $1/1000000}' /sys/class/powercap/intel-rapl-mmio:0/constraint_0_power_limit_uw
```

The heat therefore came from `performance` profile plus workload — 21 agent
sessions, a spinning udev worker and `rslsync` — not from a misconfigured
power limit.

### Corrections to the earlier analyses

- **"Journal ends abruptly, no OOM lines, hard power-off needed → GPU/kernel
  lockup"** is too narrow. A storage stall produces exactly that signature. The
  distinguishing evidence sits in `journalctl -b -1 -k`, and the collection
  commands at the bottom of this doc did not grep for it.
- The Crucial P2 being a DRAM-less budget drive was my first suspicion and it
  was wrong. 24.1 TB written, 1% used, zero media errors. The drive did the
  right thing by throttling; the laptop's cooling is what is not keeping up.
- The dock has now appeared in **two of three** incidents. The 2026-03-30 notes
  list `igb enp85s0: PCIe link lost` and an `xhci_hcd` post-resume error; this
  one had a udev worker wedged on that same `igb` NIC with `irq/124-pciehp`
  blocked. Not the cause here, but a live thread.

### Distinguishing all three on the next freeze

| Signature | Cause |
|---|---|
| Journal stops abruptly, no OOM, no nvme lines, hard power-off | GPU/kernel lockup (2026-03-30) |
| `Out of memory: Killed process`, machine recovers, uptime unbroken | memory exhaustion (2026-08-10) |
| `nvme ... timeout`, `waiting for writeback completion`, `reset controller` before the journal stops | storage stall (2026-11-17) |

### Fixes applied 2026-11-17

1. `platform_profile` set to `balanced`, persisted in
   `/etc/tmpfiles.d/platform-profile.conf` (nothing set it at boot before, so it
   reverted to `performance` every time).
2. `thermald` installed, found unusable on this platform, disabled.
3. `rslsync` stopped and **masked** — both the system unit and the `--user`
   unit, whose vendor preset is `enabled` and would have re-enabled it. Removed
   from `packages/aur.txt` and added to `packages/aur-review.txt` so
   regenerating the snapshot does not re-add it.

### Still open

*(updated after the 2026-11-17 reboot)*

- **Resolved by the reboot:** `tlp` is `active`, no D-state tasks remain, the
  spinning udev worker is gone, the NVMe over-temp alarm cleared to 0, and
  `io some` pressure fell from 81.6% to 0.12%. `platform_profile=balanced`
  persisted via the tmpfiles rule.
- **The fan does not ramp.** Steady 3,077–3,080 RPM across 83 °C to 100 °C, on
  `level: auto`, with `dytc_lapmode = 0`. Dust, dried paste, or EC policy —
  untested. `thinkpad_acpi fan_control=1` plus `echo level full-speed` is the
  diagnostic. The machine is ~1 year in service (8,765 power-on hours).
- **The dock's `igb` / `pciehp` hang.** The post-incident reboot was done with
  the dock unplugged and both cleared — but that proves nothing on its own,
  since the devices were absent. The real test is the next boot *with* the dock
  attached. Watch for a `(udev-worker)` pegged at ~99% on `0000:55:00.0` and
  `irq/124-pciehp` in D state.
- **NVMe cooling.** During the incident the drive held 73–74 °C with
  `temp1_alarm = 1` even after the chassis dropped 25 °C, so it was not purely
  inheriting CPU heat. It sits at 58 °C with the alarm clear at idle after the
  reboot, so this needs re-checking under sustained load before it can be
  called resolved.

## When the Next Freeze Happens

1. **Try SysRq REISUB** (Alt + SysRq + R E I S U B slowly)
2. **SSH in from another device**: `ssh dcruza@<IP>`
3. After reboot, collect:

```bash
journalctl -b -1 -p err..alert --no-pager
journalctl -b -1 | grep -Ei 'i915|drm|gpu|oom|hang|lockup|segfault|watchdog'
journalctl -b -1 | tail -100
dmesg -T | grep -Ei 'i915|drm|gpu|error'
coredumpctl list --reverse | head -10

# Storage stall (added after 2026-11-17). Kernel-only: the journal carries huge
# PowerShell blobs that make an unscoped grep useless.
journalctl -b -1 -k | grep -Ei 'nvme|writeback completion|blocked for more than|reset controller'
sudo smartctl -a /dev/nvme0 | grep -Ei 'Critical Warning|Temperature Time|Media and Data|Available Spare|Percentage Used|Unsafe'
```

A freeze with no OOM lines is **not** automatically a GPU hang. Check the
storage lines before concluding that — see the 2026-11-17 incident above.

Live, while it is still sluggish rather than frozen, these two tell you
immediately whether it is storage and not CPU:

```bash
cat /proc/pressure/io /proc/pressure/cpu   # io 'some' high + cpu 'some' ~0 = storage
cat /sys/block/nvme0n1/inflight            # reads writes; writes piling up = stalled
```
