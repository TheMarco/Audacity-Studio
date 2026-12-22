"""Stage the native engine and its redistributable dependencies beside the editor."""
from pathlib import Path
import os
import re
import shutil
import subprocess
import sys

root = Path(__file__).resolve().parents[2]
build, dest = (Path(a).resolve() for a in sys.argv[1:])
dest.mkdir(parents=True, exist_ok=True)
windows = sys.platform == 'win32'
binary = 'studio-engine.exe' if windows else 'studio-engine'
shutil.copy2(build / binary, dest)
for folder in ('nyquist-runtime', 'nyquist-plug-ins'):
    shutil.copytree(root / 'share' / folder, dest / 'share' / folder, dirs_exist_ok=True)

# Collect only runtime libraries actually referenced by the worker. Keep OS
# libraries (e.g. glibc) on the target system. Resolve load names, not symlinks.
qt = Path(os.environ['QT_ROOT_DIR']).resolve()
deps = build / '_deps'
search = [qt / ('bin' if windows else 'lib')]
search += [p for p in deps.glob('*/*') if p.name in ('bin', 'lib')]
runtime = [Path(p) for p in (build / 'runtime_libs.txt').read_text().splitlines() if p]
search += [p.parent for p in runtime if p.exists()]
env = dict(os.environ, LD_LIBRARY_PATH=os.pathsep.join(map(str,search)))
if windows:
    candidates = {p.name.lower(): p for folder in search for p in folder.glob('*.dll')}
    def imports(p):
        report = subprocess.check_output(['dumpbin','/dependents',p],text=True,errors='replace')
        for name in re.findall(r'(?im)^\s+([^\s]+\.dll)\s*$',report):
            if name.lower() in candidates:
                yield name, candidates[name.lower()]
else:
    def imports(p):
        report = subprocess.check_output(['ldd',p],env=env,text=True)
        if 'not found' in report:
            raise RuntimeError(report)
        for name, file in re.findall(r'\s+(\S+) => (\S+) \(',report):
            src = Path(file)
            if src.is_relative_to(deps) or src.is_relative_to(qt):
                yield name,src

pending = [dest / binary]
seen = set()
while pending:
    obj = pending.pop()
    for name,src in imports(obj):
        if name.lower() in seen:
            continue
        seen.add(name.lower())
        shutil.copy2(src, dest / name)
        pending.append(dest / name)
    if not windows:
        subprocess.run(['patchelf','--set-rpath','$ORIGIN',obj],check=True)
print('Packaged', len(seen), 'native dependencies')
