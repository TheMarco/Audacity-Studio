"""Bundle the native dependencies of a staged Audacity Studio app before signing."""

import os, plistlib, re, shutil, subprocess, sys
from pathlib import Path

app = Path(sys.argv[1]).resolve()
fw_dir = app / "Contents" / "Frameworks"
macos_dir = app / "Contents" / "MacOS"
helpers_dir = app / "Contents" / "Helpers"
audio_helper = helpers_dir / "StudioAudioWorker.app"

SYSTEM_PREFIXES = ("/System/", "/usr/lib/")
framework_dirs = []
# A cached engine may have been linked against a Qt build whose dependencies
# require a newer OS. Use only an explicitly selected, matching Qt runtime.
qt_runtime = os.environ.get("STUDIO_QT_FRAMEWORKS")
if qt_runtime and not Path(qt_runtime).is_absolute():
    sys.exit("STUDIO_QT_FRAMEWORKS must be an absolute directory.")
dylib_source_dirs = {}

def run(cmd, check=True):
    return subprocess.run(cmd, check=check, capture_output=True, text=True)

def is_macho(path: Path) -> bool:
    if path.is_symlink() or not path.is_file():
        return False
    out = run(["file", "-b", str(path)], check=False).stdout
    return "Mach-O" in out

def otool_deps(path: Path):
    out = run(["otool", "-L", str(path)]).stdout
    deps = []
    for line in out.splitlines()[1:]:
        m = re.match(r"^\s+(.+?)\s+\(compatibility version", line)
        if m:
            deps.append(m.group(1))
    return deps

def otool_rpaths(path: Path):
    out = run(["otool", "-l", str(path)]).stdout
    rpaths = []
    lines = out.splitlines()
    for i, line in enumerate(lines):
        if "cmd LC_RPATH" in line:
            for j in range(i + 1, min(i + 4, len(lines))):
                m = re.match(r"^\s+path\s+(.+?)\s+\(offset", lines[j])
                if m:
                    rpaths.append(m.group(1))
    return rpaths

def ensure_writable(p: Path):
    if p.exists() and not p.is_symlink():
        os.chmod(p, os.stat(p).st_mode | 0o200)

def copy_framework(fw_name: str, src_fw: Path) -> Path:
    dst_fw = fw_dir / f"{fw_name}.framework"
    if dst_fw.exists():
        return dst_fw
    if qt_runtime and fw_name.startswith("Qt"):
        selected = Path(qt_runtime) / src_fw.name
        def qt_version(folder):
            binary = folder / "Versions" / "A" / fw_name
            lines = run(["otool", "-arch", "arm64", "-L", str(binary)]).stdout.splitlines()
            identity = re.search(r"current version ([\d.]+)", lines[1]) if len(lines) > 1 else None
            if not identity or f"{fw_name}.framework/Versions/A/{fw_name}" not in lines[1]:
                sys.exit(f"Unrecognized Qt framework identity for {fw_name}.")
            return identity[1]
        if qt_version(selected) != qt_version(src_fw):
            sys.exit(f"Selected {fw_name} version differs from the linked Qt SDK.")
        src_fw = selected
    src_real = src_fw.resolve()
    if src_real.parent not in framework_dirs:
        framework_dirs.append(src_real.parent)
    dst_ver_a = dst_fw / "Versions" / "A"
    dst_ver_a.mkdir(parents=True, exist_ok=True)
    # The app targets arm64. Qt's SDK also ships an Intel slice.
    source = src_real / "Versions" / "A" / fw_name
    arches = run(["lipo", "-archs", str(source)]).stdout.split()
    if len(arches) > 1:
        run(["lipo", str(source), "-thin", "arm64", "-output", str(dst_ver_a / fw_name)])
    else:
        shutil.copy2(source, dst_ver_a / fw_name)
    ensure_writable(dst_ver_a / fw_name)
    # Copy Resources (Info.plist required for strict codesign)
    src_res = src_real / "Versions" / "A" / "Resources"
    if src_res.exists():
        shutil.copytree(src_res, dst_ver_a / "Resources", symlinks=True)
    # Create standard macOS framework symlinks
    os.symlink("A", dst_fw / "Versions" / "Current")
    os.symlink(f"Versions/Current/{fw_name}", dst_fw / fw_name)
    if (dst_ver_a / "Resources").exists():
        os.symlink("Versions/Current/Resources", dst_fw / "Resources")
    # Set clean install id & rpath pointing to Contents/Frameworks
    bin_path = dst_ver_a / fw_name
    run(["install_name_tool", "-id", f"@rpath/{fw_name}.framework/Versions/A/{fw_name}", str(bin_path)])
    existing_rpaths = otool_rpaths(bin_path)
    for rp in existing_rpaths:
        if rp.startswith("/") and not rp.startswith("/usr/lib"):
            run(["install_name_tool", "-delete_rpath", rp, str(bin_path)], check=False)
    for needed in ("@loader_path/../../..", "@loader_path"):
        if needed not in existing_rpaths:
            run(["install_name_tool", "-add_rpath", needed, str(bin_path)], check=False)
    print(f"  + Bundled framework: {fw_name}.framework")
    return dst_fw

def copy_dylib(src_path: Path) -> str:
    base = src_path.name
    dst = fw_dir / base
    if not dst.exists():
        real = src_path.resolve()
        dylib_source_dirs[dst] = real.parent
        shutil.copy2(real, dst)
        ensure_writable(dst)
        run(["install_name_tool", "-id", f"@rpath/{base}", str(dst)])
        # Keep the original rpaths until this binary's dependencies are examined.
        # The traversal below removes absolute paths and adds @loader_path.
        print(f"  + Bundled dylib: {base}")
    return f"@rpath/{base}"

def resolve_dep_source(dep: str, rpaths):
    if dep.startswith("/"):
        p = Path(dep)
        return p if p.exists() else None
    if dep.startswith("@rpath/"):
        rel = dep[len("@rpath/"):]
        # Check already bundled
        if (fw_dir / rel).exists():
            return None  # already present
        # Resolve against the actual linked SDK, including siblings of
        # previously copied frameworks (for example QtGui -> QtDBus).
        for base in [Path(rp) for rp in rpaths if rp.startswith("/")] + framework_dirs:
            cand = base / rel
            if cand.is_file():
                return cand
    return None

# Fixed-point traversal until zero external non-system dependencies remain
processed = set()
while True:
    all_bins = []
    for root in (macos_dir, helpers_dir, fw_dir):
        for p in root.rglob("*"):
            # The frozen audio helper is an independent nested bundle. It owns
            # its rpaths and its Python extension modules, not the outer app.
            if audio_helper in p.parents:
                continue
            if is_macho(p):
                all_bins.append(p)
    pending = [p for p in all_bins if p not in processed]
    if not pending:
        break

    for binary in pending:
        processed.add(binary)
        ensure_writable(binary)
        deps = otool_deps(binary)
        # Keep the original search paths for lookup until dependencies are copied.
        rpaths = otool_rpaths(binary)
        lookup_paths = list(rpaths)
        # After copying a library, @loader_path points inside the bundle.
        # Resolve sibling dependencies relative to its original location too.
        if binary in dylib_source_dirs:
            for rp in rpaths:
                if rp == "@loader_path" or rp.startswith("@loader_path/"):
                    lookup_paths.append(rp.replace("@loader_path", str(dylib_source_dirs[binary]), 1))
        changes = []
        for rp in rpaths:
            if rp.startswith("/") and not rp.startswith(SYSTEM_PREFIXES):
                changes += ["-delete_rpath", rp]
        if binary.parent in (macos_dir, helpers_dir) and "@executable_path/../Frameworks" not in rpaths:
            changes += ["-add_rpath", "@executable_path/../Frameworks"]
        if binary.parent == fw_dir and "@loader_path" not in rpaths:
            changes += ["-add_rpath", "@loader_path"]
        if changes:
            run(["install_name_tool", *changes, str(binary)])

        for dep in deps:
            if dep.startswith(SYSTEM_PREFIXES):
                continue
            # Framework dependency (either /opt/homebrew/.../Foo.framework/... or @rpath/Foo.framework/...)
            fw_match = re.search(r"([^/]+)\.framework/", dep)
            if fw_match:
                fw_name = fw_match.group(1)
                target_ref = f"@rpath/{fw_name}.framework/Versions/A/{fw_name}"
                if not (fw_dir / f"{fw_name}.framework").exists():
                    # Locate source .framework
                    source = resolve_dep_source(dep, lookup_paths)
                    if source:
                        src_fw = next(p for p in source.parents if p.name == f"{fw_name}.framework")
                        copy_framework(fw_name, src_fw)
                        # Newly added framework will be discovered in next outer iteration
                if dep != target_ref:
                    run(["install_name_tool", "-change", dep, target_ref, str(binary)])
                continue

            # Regular dylib dependency
            if dep.startswith("/"):
                src = Path(dep)
                if not src.exists():
                    raise RuntimeError(f"Missing dylib dependency: {dep} (referenced by {binary})")
                new_ref = copy_dylib(src)
                run(["install_name_tool", "-change", dep, new_ref, str(binary)])
            elif dep.startswith("@rpath/"):
                rel = dep[len("@rpath/"):]
                if not (fw_dir / rel).exists():
                    src = resolve_dep_source(dep, lookup_paths)
                    if src and src.exists():
                        copy_dylib(src)

# Check the staged files, including targets of symlinks and @rpath references.
missing = []
for binary in sorted(processed):
    for dep in otool_deps(binary):
        if dep.startswith(SYSTEM_PREFIXES):
            continue
        prefix, _, relative = dep.partition("/")
        root = {"@rpath": fw_dir, "@loader_path": binary.parent,
                "@executable_path": helpers_dir if binary.parent == helpers_dir else macos_dir}.get(prefix)
        if root is None or not (root / relative).is_file():
            missing.append((binary, dep))
if missing:
    print("ERROR: Unresolved bundle dependencies:", file=sys.stderr)
    for binary, dep in missing:
        print(f"  {binary} -> {dep}", file=sys.stderr)
    sys.exit(1)
audio_binaries = set()
if audio_helper.exists():
    root = audio_helper / "Contents"
    for folder in ("MacOS", "Frameworks"):
        for path in (root / folder).rglob("*"):
            if not is_macho(path):
                continue
            audio_binaries.add(path)
            identity = run(["otool", "-D", str(path)]).stdout.splitlines()[1:]
            for dep in otool_deps(path):
                # otool -L includes a library's own install name, which need
                # not match the filename of a dynamically loaded extension.
                if dep in identity or dep.startswith(SYSTEM_PREFIXES):
                    continue
                prefix, _, relative = dep.partition("/")
                base = {"@executable_path": root / "MacOS", "@loader_path": path.parent,
                        "@rpath": root / "Frameworks"}.get(prefix)
                if base and (base / relative).is_file():
                    continue
                sys.exit(f"Unresolved audio helper dependency: {path.name} -> {dep}")
    run([str(root / "MacOS" / "StudioAudioWorker"), "--self-test"])
print(f"  Verified dependencies for {len(processed) + len(audio_binaries)} binaries")

# Respect the system requirement advertised by the installer. A local
# Homebrew Qt may link libraries built only for the build machine's OS.
info_path = app / "Contents" / "Info.plist"
if info_path.exists():
    with info_path.open("rb") as f:
        minimum = plistlib.load(f)["LSMinimumSystemVersion"]
    def version(value):
        return (tuple(int(n) for n in value.split(".")) + (0, 0))[:3]
    for binary in sorted(processed | audio_binaries):
        commands = run(["otool", "-arch", "arm64", "-l", str(binary)]).stdout
        target = re.search(r"\bminos ([\d.]+)|LC_VERSION_MIN_MACOSX\s+cmdsize \d+\s+version ([\d.]+)", commands)
        if not target:
            sys.exit(f"Cannot determine arm64 deployment target for {binary}")
        required = target.group(1) or target.group(2)
        if version(required) > version(minimum):
            sys.exit(f"{binary.name} requires macOS {required}, but the app targets {minimum}. "
                     "Rebuild with a compatible Qt SDK and dependencies before signing.")
    print(f"  Verified arm64 deployment targets for macOS {minimum}")
