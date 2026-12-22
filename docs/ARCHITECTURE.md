# How Disker works

Notes for anyone reading or changing the code. Nothing here is needed to use the app.

## Targets

| Target       | What it is                                                                          |
| ------------ | ----------------------------------------------------------------------------------- |
| `DiskerCore` | Scanning, analysis, and Mole integration. No SwiftUI, so it is testable headlessly.  |
| `Disker`     | The SwiftUI app.                                                                    |
| `diskerctl`  | A headless harness for cross-checking the scanner against `du` and `df`.            |

`DiskerCore` deliberately imports no SwiftUI. The scanner can then be exercised and benchmarked
without launching a GUI, which mattered a great deal while Xcode Previews were unavailable.

```sh
swift run diskerctl scan ~/Documents --depth 2
swift run diskerctl volumes
swift run diskerctl recommend
swift run diskerctl mole
```

## Scanning

Traversal uses **`getattrlistbulk(2)`** rather than `FileManager.enumerator`, returning many
directory entries per syscall.

It requests `ATTR_FILE_ALLOCSIZE` — bytes actually on disk — rather than `ATTR_FILE_DATALENGTH`.
Logical length overstates sparse files and understates nothing useful; allocation size is what a
user means by "how much space is this taking".

Fields come back packed without padding, so they are decoded with `loadUnaligned`.

### Volume boundaries

This is the subtlest part of the scanner. **Members of an APFS volume group report identical
`st_dev`**, so the usual "compare device IDs and stop when it changes" technique silently fails
on modern macOS, and following firmlinks counts the data volume twice. An early build reported
427 GB used on a 228 GB disk that way.

Boundaries instead come from `/usr/share/firmlinks` and `getmntinfo(3)`, with
`statfs().f_mntfromname` identifying which volume a path really belongs to. `VolumeBoundaries`
holds this, and the test suite asserts a scan of the system volume cannot exceed its capacity.

### Deduplication

Hardlinks and APFS clones are counted once, keyed on `(device, fileID)`. Only entries with a
link count above one are tracked, which keeps the set small. Which occurrence "wins" is not
defined — it does not affect totals.

### Parallelism

Traversal runs on a fixed pool of workers pulling from one shared stack of directories
(`TraversalQueue`). Each finished directory is assembled into an immutable `FileNode` by
whichever worker completes its last child, cascading upward to the root.

It first fanned out only across the root's immediate children, which made a scan take as long
as its single largest subtree — real disks are lopsided enough that one thread ended up walking
two thirds of the volume while the rest idled. A full scan took 31s at 27% CPU, about one core
of eight.

The obvious repair — `DispatchQueue.concurrentPerform` at every level rather than just the root
— **does not work**, and is worth recording so nobody retries it. `concurrentPerform` runs
iterations on the calling thread plus whatever pool threads are free; once the outer region has
claimed the pool, an inner region finds nothing spare and quietly runs on the caller alone, i.e.
serially. With a deliberately generous fan-out budget that recorded *zero* refusals, `Users`
still took 27.0s inside a whole-volume scan against 16.1s scanned by itself. The pool was the
ceiling, not the budget.

With a real work queue the same volume scans in roughly 9s. Traversal is bound by syscall
latency rather than bandwidth or CPU, so oversubscribing cores is correct: 49.6s on one worker,
13.5s on four, ~9s from eight upward, turning back up past about twenty as contention takes
over. Hence a default of twice the core count, capped at 16.

A stack rather than a queue, because taking the most recently discovered directory keeps a
worker near the subtree it just read and avoids holding an entire breadth-first level in memory.
Balance is automatic: a worker that finishes a small subtree immediately takes more work.

### Permissions

`EPERM` is expected, not exceptional. Unreadable directories are counted and reported, so a scan
without Full Disk Access is presented as a lower bound rather than a confidently wrong total.

`EINTR` is **not** a failure and must be retried. An interrupted `open` is indistinguishable to
the caller from a denial, so it marked a perfectly readable directory unreadable — dropping its
contents from the total and inflating the "N items could not be read" notice that is supposed to
mean "grant Full Disk Access". It only appeared under concurrency: the same volume reported 217
unreadable directories with one worker and 227 with sixteen, the difference being exactly nine
interrupted opens. `getattrlistbulk` needs the same treatment, where a negative return was being
read as end-of-directory and would silently truncate a listing mid-way.

Without Full Disk Access, a directory the process may not enter costs a flat **~21 seconds**
before failing, not a prompt `EPERM`. That is a system-wide cost — a plain `/bin/ls` pays it
too — and it dominates everything else: enough such directories and every worker sits in the
kernel while the app appears frozen at 0% CPU. This is the usual answer to "the scan hangs".

### Diagnostics

Two environment variables, both off by default:

| Variable | Effect |
| --- | --- |
| `DISKER_SCAN_STATS=1` | Worker count, directories processed, peak queue depth, and every unreadable directory with its errno |
| `DISKER_TRACE_OPENS=1` | `OPEN`/`DONE` around each directory read |

The pairing in the second is the point. A scan that looks hung is nearly always blocked in
`open(2)`, and the paths with an `OPEN` and no matching `DONE` name exactly which ones:

```sh
DISKER_TRACE_OPENS=1 swift run diskerctl scan / 2>trace.log
awk '/^OPEN /{sub(/^OPEN /,"");o[$0]++} /^DONE /{sub(/^DONE /,"");d[$0]++} \
     END{for(p in o) if(o[p]>d[p]) print p}' trace.log
```

## Safety

Deleting the wrong thing is the failure mode that matters here, so the rules are explicit and
tested. `SafetyPolicy` is the enforcement point.

- Everything removed from the chart, inspector and Recommendations goes through
  `FileManager.trashItem` and registers with `UndoManager`. The one `removeItem` on user files is
  Empty Trash.
- Installers and Uninstall move files to the Trash too (`MoleRemoval`), and only paths their
  preview listed whose identity has not changed since. `RemovalGuard` refuses system folders
  whatever the preview says.
- **Mole's Clean and Purge delete permanently**, and Clean empties the Trash unless it is
  protected. `MoleRunGate` allows a run only against a recent preview taken with the same options
  and the same Mole settings files, and the confirmation says the deletion is permanent.
- **Installed software is never suggested.** Global package-manager roots are excluded:
  `/opt/homebrew/lib/node_modules`, `~/.bun/install/global`, nvm/volta/asdf/rbenv/pyenv version
  directories, Homebrew's Cellar, and others. An early version offered to delete the directory
  holding globally installed CLI tools, which would have uninstalled them.
- **Bundle boundaries stop traversal**, so a `node_modules` vendored inside a `.app` is never
  offered.
- The user's Mole whitelist at `~/.config/mole/whitelist` is honoured. Paths are normalised
  first: scanning produces `/System/Volumes/Data/Users/...` while whitelist entries are written
  as `/Users/...`, and without folding those together no protection ever matched.

`isExcluded` (stop traversing) is deliberately distinct from `containsProtectedContent` (do not
offer this, but keep walking). Conflating them made every ancestor of a protected path protected
too, which pruned the entire home directory from the results.

## Running Mole

Mole is a separate process, located on `PATH` and never bundled. See
[THIRD-PARTY.md](THIRD-PARTY.md) for why that boundary matters legally.

**Mole never runs at launch.** A preview is slow and competes with the scan, so it starts only
when the user asks. `MoleReportCache` keeps the last figure for display, with its age; a run
always needs a fresh preview.

**Mole needs no terminal.** `MoleProcess` starts it with standard input on `/dev/null`, which
puts every command on its non-interactive path, and reads its output through pipes. Where that
path cannot finish the job, Disker does the last step itself:

| Tool | Who does the work |
| --- | --- |
| Clean, Purge | Mole |
| Installers | `InstallerScanner` finds them, `MoleRemoval` moves the ticked ones to the Trash |
| Uninstall | Mole's dry run is the plan, `MoleRemoval` moves those rows to the Trash |
| Optimize | Mole, plus `AdminTasks` for the steps that need an administrator |

Administrator steps go through macOS's own password prompt, so Disker never sees the password.
Clean's system caches are the one job Mole does only with a terminal, so `MoleHandoff` offers it
there as an option.

Note when debugging that `mole` is a Bash script; the process that actually appears is
`.../libexec/bin/clean.sh`, so that is what to match on when checking whether a preview is
running.

**Children get default signal dispositions before `exec`.** launchd starts GUI apps with
`SIGTERM` set to `SIG_IGN`, and unlike an installed handler — which `exec` resets — an ignored
disposition survives `execve`. Mole wraps part of its work in a shell timeout that spawns a
`sleep 300` watchdog, kills it when the work finishes, then waits on it. Inheriting the ignore
made those kills no-ops, so the wait ran the full 300 seconds: output stopped dead mid-run and
the window looked frozen. Measured 375s with the ignore inherited, 70–87s without. The same
inheritance left orphaned processes that no `SIGTERM` could reach.

## Interface notes

- `.containerBackground(for: .window)` is required for glass to show through.
  `NavigationSplitView` paints opaque panes above `.background`.
- Chart clicks use `NSEvent.clickCount` via an AppKit view, avoiding the delay SwiftUI adds
  while waiting to disambiguate a double-tap.
- **Scaling glass moves its content.** Inside a `GlassEffectContainer`, `scaleEffect` on a glass
  view enlarges the shape but leaves the content unscaled and pinned to its top-left. Grow the
  glass by its frame and scale the content before the glass is applied, as the hub does.
- **The drill stack must never skip a level.** `AppModel.drillPath` is the only record of
  where the chart is, so breadcrumbs, absolute paths, and category colours are all derived
  from it. Drilling into an outer ring moves several levels at once, and appending only the
  clicked node lost the ones in between — one double-click then produced a breadcrumb missing
  a folder, a grey chart (classification never saw the `Users` prefix), and a path that
  pointed at nothing. `FileNode.chain(to:)` returns the whole descent, and everything that
  classifies a path takes `rootComponents` so the legend cannot disagree with the wedges.
- Recommendation rows are backed by `List`. An earlier `LazyVStack` version with a computed
  `displayPath` recalculated per row per render pushed the app to 70–90% CPU and 3 GB of memory.

## Building and signing

`Tools/bundle.sh` assembles `Disker.app` by hand — compile, lay out the bundle, generate the
icon with `sips`/`iconutil` since `actool` is unavailable outside Xcode, then sign.

macOS keys Full Disk Access to **code signing identity**. A plain ad-hoc signature changes on
every build, revoking the grant each time. `Tools/create-signing-identity.sh` creates one
self-signed certificate in the login keychain so the grant survives rebuilds.

`Tools/release.sh` deliberately does the opposite and signs **ad-hoc**, because that certificate
is trusted only in the keychain that created it; elsewhere the bundle fails validation and
Finder reports the app as damaged, which is harder to get past than the ordinary
unidentified-developer prompt. It packages with `ditto`, which preserves the signature and
symlinks that `zip -r` would mangle.

## Testing

`Tools/test.sh` wires up swift-testing, which needs `-F` plus rpaths to both
`.../Developer/Frameworks` and `.../Developer/usr/lib` when running under Command Line Tools.
