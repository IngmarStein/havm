# Disk Images and UTM Import

## APFS Sparse Files

Raw disk resize uses `ftruncate` (seek + write zero byte). APFS automatically hole-punches.

## ASIF Tolerated, Never Produced

havm's own disk stays raw. ASIF buys nothing on APFS, where `ftruncate` already leaves a sparse file (34 GiB logical, ~6 GiB allocated), and measured boot time was identical (35 s either way); Apple documents both formats as supported by `VZDiskImageStorageDeviceAttachment` even though its header still claims raw only.

But a disk can *arrive* as a container — `import-utm` copies a UTM VM's disk verbatim, and a user may drop one in place — and treating a container as a raw file is how you silently ruin it: `ftruncate` appends zeros, the guest keeps its original disk, and the log claims a resize.

So `DiskImageSupport`:
- Reads the format from the first four bytes (`shdw`) rather than the file name.
- Reports the size recorded *inside* the container instead of the file's length.
- Resizes through `DiskImageKit` (`truncate(blockCount:)`, macOS 27+) or `diskutil image resize --image-only` (macOS 26).
- Patches the console cmdline against the **attached block device**: `diskutil image attach --noMount --plist` returns a node owned by the attaching user, so it needs no privileges, mounts nothing, and drops no `.fseventsd` on the guest's ESP.

`DiskImageKit` is `@_weakLinked` plus `.linkedFramework`, the same shape as `AccessoryAccess`, so the macOS 15 target is untouched; below macOS 26 the container cannot be read at all and havm says so instead of guessing. Raw keeps `ftruncate` — routing it through the container path would add a macOS 27 gate to one syscall and change nothing. `diskutil` is a system binary, the same class as the `/usr/bin/ssh` the shutdown chain already runs, and its `--plist` keys are stable where its human-readable output is localised.

## Foreign Containers Refused, Never Converted

`DiskImageKind` has a third case for a format havm recognises by magic but cannot read: qcow2 (`QFI\xfb`) and VMDK (`KDMV`). Only those two, because they are the ones that can plausibly reach `haos.img` by hand — a qcow2 from Proxmox or UTM's QEMU backend, a VMDK from VMware. UTM's Apple backend stores raw, ASIF and layered ASIF only (`Services/UTMAppleDiskImage.swift`), and `import-utm` already refuses a QEMU bundle by its `Backend` key, so an import never carries one of these.

The refusal lives at the two chokepoints that would otherwise ruin the file:
- `VMController.createConfiguration` throws `VMConfigError.unsupportedDiskImage` before the framework can boot a container as if it were raw.
- `HAOSSetup.ensureDiskSize` returns without `ftruncate` — appending zeros to a qcow2 leaves the guest on the disk it started with while the log claims a resize, the same failure the ASIF path exists to avoid.

`info(at:)` returns `nil` for these, since the file's length is not the disk's size. The message names the format and gives the `qemu-img convert -O raw` command; havm does not convert, because a converter that mishandles backing files or snapshots is how data is lost.

## Layered Images Booted as Stacks

UTM's Apple backend on macOS 27+ keeps snapshots as `<image>.<name>.asif` files beside the base (naming from `UTMAppleDiskImage.layerFileURLs`). `DiskImageSupport` reports `.stacked` when an ASIF base has such siblings, and `LayeredDisk` does the rest:

- Reads each layer's identifier and orders the chain by parent UUID (a layer whose parent is the base is normalized to `nil`, which is where the chain stops — the same rule UTM uses).
- Opens the stack with every layer read-only except the top, which is where the guest writes.
- Uses `VZDiskImageStorageDeviceAttachment(diskImage:)` (macOS 27+, the same way UTM boots one), so below macOS 27 a layered image is refused, as UTM refuses to create one there.

This must **never** degrade to the URL attachment: that *succeeds* on a layered base and silently boots the guest as of the first snapshot.

Two paths do not apply to a stack and skip it with a warning:
- `ensureDiskSize` — a stack cannot be truncated; every layer above the base was built on it as it is (UTM throws `hasSnapshots` here too).
- Console cmdline patch — `diskutil image attach` reaches the base only, and writing the base would change what every layer was built on, so `--console` loses the guest's kernel messages on a layered disk.

`import-utm` copies the chain rather than refusing it: the base and every layer are cloned and renamed with the destination (`haos.img.current.asif`), layers left beside a disk being replaced are removed first — a layer is found by the name of the image it sits on, so a stale one would stack onto the new disk — and the copied chain is reopened to prove it still resolves, because a chain with a hole is not a disk.
