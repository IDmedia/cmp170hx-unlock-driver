# CMP 170HX Unlock Driver

An Unraid plugin that installs a patched Nvidia driver for the **CMP 170HX**, unlocking the card's full memory
and making it usable from Docker containers. The patches come from
[cmpunlocker](https://github.com/amoghmunikote/cmpunlocker).

The plugin installs the driver that matches your running Unraid kernel at every boot, shows the unlock status on
a settings page, and tells you before an Unraid upgrade would leave the card without a driver.

![The plugin's settings page with an unlocked 8 GB card: 64 GiB memory, PCIe gen 2, ECC enabled](docs/status-page.png)

Problems? Use *Download diagnostics* on the plugin page and include the file in your report.

## Requirements

- Unraid 7.x.
- A CMP 170HX (8 GB model `10de:20c2` or 10 GB model `10de:2082`) installed in the server.
- Internet access at boot the first time a kernel is used. After that the driver is cached on the flash drive.
- About 400 MB free on the flash drive.
- The **Nvidia Driver plugin must not be installed.** This plugin replaces it (see below).

## Install

1. Remove the Nvidia Driver plugin if you have it, and reboot.
2. In Unraid, go to *Plugins > Install Plugin* and paste:

   ```
   https://github.com/IDmedia/cmp170hx-unlock-driver/raw/main/cmp170hx-unlock-driver.plg
   ```

3. Open *Settings > Utilities > CMP 170HX Unlock Driver*.
4. **Shut the server down completely**, wait until power drops, and power it on again. A warm reboot is not
   enough: the card only finishes unlocking after a cold boot.
5. If Docker was already running when you installed, disable and re-enable it (*Settings > Docker*).

## Conflict with the Nvidia Driver plugin

Both plugins install an Nvidia driver, so only one can be installed.

- Installing this plugin while the Nvidia Driver plugin is present is refused.
- If the Nvidia Driver plugin appears later, this plugin installs nothing at boot and notifies you.

If you used the manual `cmpunraider.sh` script before: run `bash cmpunraider.sh uninstall`, remove the Nvidia
Driver plugin, reboot, then install this plugin.

## What it does at boot

1. Checks for the Nvidia Driver plugin and for a CMP 170HX on the PCI bus.
2. Uses the cached driver packages, or downloads them from this project's releases and verifies their
   checksums. The driver comes in two parts: the Nvidia userspace (libraries, firmware, container toolkit,
   ~430 MB, one per driver version) and the patched kernel modules (small, one per kernel). After an Unraid
   upgrade that keeps the driver version, only the modules are downloaded.
3. Installs both, loads the driver, optionally reloads it and retrains the PCIe link to Gen2 (and a fuse-burned
   8 GB card on to Gen3 or Gen4, see below), and sets up Docker (CDI and the container runtime) for the GPU.

The boot step never makes Unraid fail to start. If something goes wrong, the plugin records a state, sends a
notification and exits normally.

## Unraid updates

Each Unraid release has its own kernel, and the patched driver has to be built for that exact kernel. Builds are
published automatically once the required kernel files exist, which may be some time after an Unraid release.

- **Before you upgrade:** the plugin checks whether the next Unraid release has a matching driver at boot, once a
  day and whenever you open its page. An unsupported release gets a red *Do not upgrade to Unraid X yet* banner
  at the top of the page and an Unraid notification. Only upgrade when it shows as supported. Unraid does not let a plugin block an upgrade, so
  this is a warning only. If the check cannot find out, it says so; it never reports "supported" without proof.
- **If you upgrade anyway:** no driver is installed for the new kernel, you get a notification, and your
  settings are kept. The array and Docker start normally, but the GPU has no driver. The driver installs on a
  later boot once a build is published, or use *Re-check now* and *Download package now* on the plugin page.

## Settings

| Setting | Meaning |
|---|---|
| Nvidia driver version | `latest` or a specific version. Only versions built for your kernel are listed. |
| cmpunlocker version | `latest` or a specific cmpunlocker tag. Only built versions are listed. |
| Card profile | `Auto-detect` (recommended), 8 GB, 10 GB, or both models. A profile that contradicts the detected card is refused at boot. |
| PCIe speed | `Automatic` (default), `Up to Gen3`, `Gen2 only`, or `Off`. Every card is retrained to Gen2 at boot; a fuse-burned 8 GB card then goes on to Gen3 by itself, and to Gen4 only when its *Card in bus* row is set to `Gen4` (see below). `Up to Gen3` also ignores Gen4 in the card rows. `Off` leaves the link alone. |
| 80 GB memory | `Automatic` (default), `Log only`, or `Off`. Only matters for a fuse-burned 8 GB card (see below). |
| Card in bus *XX* | One row per 8 GB card: *PCIe* (`As set above`, `Gen4 (tried at next boot)`, `Gen2 only`) and *80 GB* (`As set above`, `Automatic`, `Log only`, `Off`) for that card alone. The setting belongs to the slot (PCI bus), not the card. |
| Update notifications | At boot and once a day (8-10 am): warns about unsupported Unraid releases and downloads newer drivers when the version is `latest`. Reboot to install them. |
| Driver builds | `Stable` (default) or `Testing (pre-release)`: driver builds published for testing before they go to everyone (see *Releasing a new build*). Click *Download package now* after changing it. |

If the version you selected is not available for your kernel, the newest available build for your card is
installed instead and you are notified.

## Status page

*Settings > Utilities > CMP 170HX Unlock Driver* shows:

- Unraid version, kernel, and whether a patched driver exists for it.
- Detected cards, loaded driver, installed and cached package.
- Per GPU: memory (unlocked, stock or unexpected size), PCIe generation, ECC mode.
- Health checks: driver loaded, memory unlocked, the unlock marker in the kernel log, the Gen2 retrain log, the
  Gen3/Gen4 log, slots the PCIe speed-up was disabled for (with a *Retry PCIe speed-up* button), and each 8 GB
  card's 80 GB decision.
- Support status of newer Unraid releases.
- A diagnostics download for bug reports.

Expected memory once unlocked: about 65536 MiB on the 8 GB model (81920 MiB on a fuse-burned card with the 80 GB
layout) and about 40960 MiB on the 10 GB model. An idle card can report a lower PCIe generation than it is
capable of.

## Fuse-burned 8 GB cards: 80 GB and PCIe Gen3/Gen4

An 8 GB card that was unlocked permanently (voltage glitch and fuse burn, for example with
[cmp170hx-8gb-vfi-tools](https://github.com/darkmaniac7/cmp170hx-8gb-vfi-tools)) can have more memory and a
faster link than cmpunlocker gives it. The plugin reads this from each card itself; stock cards are not affected.

**80 GB.** cmpunlocker sets up 64 GiB on every 8 GB card. The driver packages also carry that project's
`fb-geometry-80g.patch`: a card that reports exactly 10 of its 12 memory partitions active, with consistent
masks and no partition marked defective in use, gets 80 GiB (LMR `0x28B`) instead. On any other card it reads no
registers past the boot-time memory size and changes nothing. If the 80 GiB values do not read back, or the
driver's firmware fails to start with them, the card falls back to 64 GiB by itself. *80 GB memory: Log only*
reports which cards would qualify without using it; *Off* gives every card 64 GiB. Test the whole memory of a
newly burned card before you rely on it.

**PCIe Gen3 and Gen4.** At boot, after the Gen2 retrain, the plugin reads each 8 GB card's PCIe fuses (read
only):

| Fuses | The card gets |
|---|---|
| stock | Gen2, as before |
| `OPT_DISABLE_GEN3_SPEED` and `OPT_PCIE_BOOT_GEN3_DIS` cleared | Gen3: the driver option `RMPcieLinkSpeed=0x5` for that card only, then a Gen2 to Gen3 walk through the driver |
| also `OPT_PCIE_BOOT_GEN23_DIS` and `PCIE_MAGIC_BITS_D` bit 25 cleared | Gen3 as above. Gen4 once you set the card's *Card in bus* row to `Gen4`: the Gen3 walk, then the seven PHY writes and one retrain to Gen4 |

**Nothing here is permanent.** The plugin never writes a fuse. Gen3 and Gen4 change link settings and PHY
registers that reset at every power-off, which is why they are redone at every boot. A cold power cycle always
brings the card back as it was burned.

**Why Gen4 is your choice per card.** The Gen4 writes are the one step that can take the host down: in the lab an
EPYC server halted on it until the way the registers are written was fixed (no halt since), and one slot dropped
its card once the link went to 16 GT/s. So Gen4 runs only on cards you set to `Gen4`, and the first boot after you
do is the try: be ready to power the server off and on if it freezes. If it freezes or the card is lost, the next
boot finds the marker the plugin wrote to the flash drive before the step, disables Gen4 for that slot and comes up
at Gen3; it never loops. If Gen4 holds, the card gets it at every boot, and the plugin keeps checking every 5
minutes: a card that later falls off the bus at Gen4 (Xid 79) gets Gen4 disabled for its slot before the next boot.
Do not unload and reload the nvidia driver while a card is at Gen4 (the lab saw the probe fail); reboot instead.

The steps are those of cmp170hx-8gb-vfi-tools `tools/pcie`, one card at a time, each with its own checks; a
step that does not hold puts the card back one generation. The fuse read and the seven PHY writes are done by
`cmp-pcie-tool`, a C port of that project's Python scripts that ships in the driver packages, so nothing extra
(no Python) is needed on the server. Gen4 is only tried when the slot's root port supports 16 GT/s. Expect about
1 minute per card for Gen3 and about 1.5 minutes more for Gen4, in the plugin's boot step. Link width (x4 stock,
x16 with the capacitor mod) is kept as the card trained it. Driver packages from before build 2 have no PCIe
tools: every card then stays at Gen2 and the log says so.

If the server goes down during a card's step, the next boot disables that step for that slot (the marker lives
in `pcie-guard/` on the flash drive) and notifies you; a card lost off the bus during a step is handled the same
way and needs a full power-off. The status page lists disabled slots and has a *Retry PCIe speed-up* button.
A Gen4 attempt that wrote to the card but did not end at Gen4 also disables Gen4 for that slot (with a
notification), so the PHY writes are not repeated at every boot. Some slots cannot hold Gen4 reliably (risers in
particular): leave such a card at *As set above* or *Up to Gen3*.

## Troubleshooting

- **Memory still stock (8192 / 10240 MiB):** make sure you did a full power-off, not a warm reboot, and that the
  status page shows the patched package as installed.
- **"Kernel ... is not supported yet":** no patched driver is published for your Unraid version. Nothing is
  broken; wait for support, then reboot.
- **"Driver not installed":** the release server was unreachable at boot. Check the internet connection and reboot.
- **Gen1 instead of Gen2:** check the Gen2 retrain log on the status page, and that *PCIe speed* is not *Off*.
- **A burned card stays at Gen2 or Gen3:** the Gen3/Gen4 log on the status page names the fuses it read and why
  it stopped; the per-step logs are in `/var/log/cmp-pcie/` and in the diagnostics. A card still at 64 GiB
  after a burn: see its line under *80 GB memory check*.
- **Anything else:** download the diagnostics from the plugin page and include it in your report.

## Uninstall

Remove the plugin in *Plugins*. This removes the driver packages, the cron entry, the modprobe option, the CDI
file and the plugin's settings and cache on the flash drive. Reboot afterwards: the loaded driver stays active
until then.

## How it is built

The packages are built by GitLab CI on the maintainer's GitLab and published as releases of this GitHub
repository (a push mirror of the GitLab one):

| Release tag | Contents |
|---|---|
| `nvidia-<driver>` (e.g. `nvidia-615.71.09`) | `cmp170hx-nvidia-<driver>-x86_64-1.txz`: the stock [unraid-nvidia-driver](https://github.com/unraid/unraid-nvidia-driver) package of that driver version without its kernel modules. Taken from whichever kernel's release has it, so a driver stays available after Unraid stops building it for new kernels. |
| `<kernel>` (e.g. `6.18.58-Unraid`) | `cmp170hx-modules-<driver>-<cmpunlocker>-<profile>-<kernel>-<build>.txz`: the cmpunlocker-patched open kernel modules (plus the 80 GB geometry patch, the RM link-speed helper `cmp-pcie-speed` and `cmp-pcie-tool`), plus `manifest.json` listing them, their checksums and the userspace package each needs, and while a build is in testing `manifest-testing.json` (see below). |

The plugin only downloads from these releases, so an outage upstream cannot break an installed system. A new
kernel needs a pre-compiled kernel tree from [ich777/unraid_kernel](https://github.com/ich777/unraid_kernel);
until that exists, the kernel stays unsupported.

### What CI builds

`versions.json` decides, and everything else is worked out by `ci/discover.sh`:

| Key | Meaning |
|---|---|
| `min_kernel` | Oldest Unraid kernel to build for. |
| `cmpunlocker` | cmpunlocker tags to build. The drivers come from each tag's `driver/VERSION`. |
| `drivers_per_tag` | How many of a tag's drivers to build (newest first). The plugin picks the newest by default; older ones are a fallback users can choose. |
| `profiles` | Card profiles to build. |
| `build` | Build number of the modules packages (default 1). Raise it when the build itself changes (for example `ci/patches/` or `ci/tools/`): every package of an older build counts as missing and is rebuilt, the manifest then lists only the newest build, and the plugin downloads it at its next daily check (with update notifications on and a version set to `latest`) or on *Download package now*. |
| `channel` | `stable` (default) or `testing`: where new builds are listed. See *Releasing a new build*. |

Every combination that is not in a kernel's `manifest.json` yet gets built, so adding a tag also builds it for
kernels that are already published. Nothing is ever deleted from a release by CI.

### Pipeline

- **Every push and merge request:** shellcheck, `php -l`, the off-box tests of `cmp.sh` (`tests/cmp_test.sh`,
  stubbed system commands and a local release server), a check that the committed plugin package matches
  `source/` and the `.plg` (`tests/plugin_package_test.sh`), `cmp-pcie-tool` built with `-Werror` and run against a
  fake card (`tests/pcie_tool_test.sh`), and the manifest logic of `ci/publish.sh` (`tests/publish_test.sh`).
- **On `main`, when `versions.json`, `ci/` or `.gitlab-ci.yml` change, on the schedule, or run by hand:**
  `discover` generates a child pipeline: `userspace:<driver>` jobs, then per kernel `build:<kernel>` (in
  ich777's build image for that kernel) and `publish:<kernel>`. A combination that fails to build does not
  hold back the others.
- **On the schedule:** `check-upstream` opens a merge request when cmpunlocker publishes a new tag. Merging it
  builds the tag for every kernel.

### Maintainer setup (once)

1. GitHub: push mirror from GitLab (*Settings > Repository > Mirroring repositories*) to
   `https://github.com/IDmedia/cmp170hx-unlock-driver.git`. CI creates every release tag in GitLab first
   (`ci/prepare-release.sh`), so the mirror carries the tags; a tag that existed only on GitHub would be deleted by
   the mirror and its release would turn into a draft. Don't delete these tags in GitLab.
2. GitLab CI/CD variables (masked, protected):
   - `GITHUB_TOKEN`: fine-grained GitHub token for `IDmedia/cmp170hx-unlock-driver`, *Contents: read and write*.
   - `CI_PUSH_TOKEN`: project access token, role Developer, scope `write_repository` (release tags in GitLab,
     check-upstream merge requests).
3. GitLab pipeline schedule on `main`, e.g. every 6 hours (`17 */6 * * *`).
4. Runner: tagged `linux`, any Docker executor with ~10 GB free disk. No privileged mode, no access to the Unraid servers.

### Day to day

- Change the plugin UI or `cmp.sh`: edit under `source/`, add a `###<version>` entry to `<CHANGES>` in the
  `.plg`, run `bash source/makepkg-unraid.sh <version>` on Linux or WSL, and commit `packages/` and the `.plg`.
  CI fails if you forget.
- Rebuild one kernel: *Build > Pipelines > Run pipeline* on `main` with `FORCE_KVER=6.18.58-Unraid`.

### Releasing a new build

A raised `build` changes the driver of everyone on `latest`, so it goes through testing first:

1. Raise `build` and set `"channel": "testing"` in `versions.json`; push. CI builds every package again and lists
   them in each kernel's `manifest-testing.json` only. `manifest.json` stays as it is, and plugin versions before
   2026.12.20 never read the testing manifest. (A kernel with no `manifest.json` yet gets the build in both: there
   is nothing released for it to protect.)
2. On a test server: *Driver builds: Testing (pre-release)*, *Download package now*, reboot, check.
3. Set `"channel": "stable"`; push. `discover` sees the build in `manifest-testing.json` and runs
   `ci/publish.sh <kernel> --promote`: the entries move to `manifest.json` (the files are already in the release,
   nothing is rebuilt) and `manifest-testing.json` is removed.

A plugin change that needs the new build should reach users only with step 3: keep the `.plg` and `packages/`
at the released version until then (users get the `.plg` from `main`).
- The GitHub repository name lives in two places: the `repo` entity in the `.plg` and `GH_REPO` in
  `.gitlab-ci.yml`.

### Manual check on a server without a CMP 170HX

Install the `.plg`, open the settings page (status, upgrade check, version lists), then set *Card profile* to
8 GB and reboot. The plugin downloads, verifies and installs both packages; `nvidia-smi` and `nvidia-ctk`
exist, and only loading the module fails, so the page reports *Driver installed but not loaded*. Remove the plugin afterwards
and reboot.

## Credits and licenses

- The unlock itself is the work of [cmpunlocker](https://github.com/amoghmunikote/cmpunlocker) (GPL-2.0) and its
  contributors. This plugin only packages it for Unraid.
- The plugin structure derives from [unraid-nvidia-driver](https://github.com/unraid/unraid-nvidia-driver) (MIT).
- Kernel trees used by CI come from [ich777/unraid_kernel](https://github.com/ich777/unraid_kernel).
- The 80 GB geometry patch (`ci/patches/fb-geometry-80g.patch`, GPL-2.0) and the PCIe Gen3/Gen4 scripts
  (`source/.../pcie/`, MIT) come from [cmp170hx-8gb-vfi-tools](https://github.com/darkmaniac7/cmp170hx-8gb-vfi-tools);
  the RM link-speed helper (`ci/patches/set_pcie_speed.c`, MIT) from
  [cmp170hx-10gb-pcie-gen4](https://github.com/darkmaniac7/cmp170hx-10gb-pcie-gen4).

See [NOTICE](NOTICE) for details. This project is not affiliated with Unraid, Nvidia, or the upstream projects.
