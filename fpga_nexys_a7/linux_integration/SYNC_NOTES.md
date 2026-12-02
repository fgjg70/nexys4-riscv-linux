# 2026-12-02 integration synchronization

The integration directory includes the latest local build, boot, terminal, CPU diagnostic and VGA regression helpers. Tool installations, generated simulation work directories and workstation backups remain local.

The root RTL combines upstream `c3fba82` (including `71d5803` CPU fixes) with the local VGA pipeline changes. The upstream CPU implementation is retained in full: it already includes and supersedes the local stalled-call fix. The archived 80 MHz hardware was built before these additional upstream CPU changes; its results must not be attributed to the merged root RTL.

The board-validated 80 MHz bitstream, flash image, routed checkpoint, exact source inputs, checksums and historical signoff are in `../../releases/2026-12-02-vgapipeline-80mhz/`. Use its `rebuild.py` for the archived hardware. Linux 6.19.5 boot, shell, terminal process and five VGA status samples passed. Physical display confirmation is pending; SD and Flash were not written.

The original integration wrappers preserve the workstation layout with a separate `nexys4-riscv-linux/` checkout beside the scripts. Their fixed revision guards intentionally reject newer source versions. For current root RTL builds use the root README; for the board-validated archive use the release rebuild entry point.

Merged-source verification results are recorded in `docs/SYNC_2026-12-02.md`.

The archived 80 MHz configuration was subsequently persisted to Flash. Full readback matches the published SPIx4 image, the Flash tail is unchanged, and a reload from Flash reached the Linux BootROM. The SD card and original Linux image remain unchanged; Linux is loaded into DDR over UART. See `Flash固化与恢复说明.md` for the backup, verification and recovery procedure. This does not extend the archived hardware results to the merged root CPU.

The SD boot path was subsequently completed: after backing up the original boot region, an NX4L boot layout and terminal initramfs overlay were written and readback-verified. The original Linux image remains byte-identical. A user-performed power cycle loaded Linux and automatically started the terminal from SD without JTAG programming or host payload upload. VGA runtime checks passed, and the user confirmed stable display and correct Backspace deletion. See `SD开机自动终端说明.md`; this final physical acceptance supersedes the earlier pending state for the archived hardware.
