#!/usr/bin/env bash
# Prove the 3 tier wheels stack: core alone = IO-free offline compute; +io = every
# reader/writer; +rendering imports. Rendering does NOT hard-require io: step 4
# proves core rendering works with io absent while the bridge modules that link
# io raise the install-cvista[io] hint.
#
# Env:
#   WD       tier-wheels dir              (default /tmp/tier-wheels)
#   PYBIN    python to build the venv     (default python3, must be >=3.12 for abi3)
#   LDP      extra LD_LIBRARY_PATH        (optional; wheels resolve siblings via $ORIGIN)
set -euo pipefail
WD=${WD:-/tmp/tier-wheels}
PYBIN=${PYBIN:-python3}
LDP=${LDP:-}
# Version-agnostic globs: the wheel version tracks the VTK base (9.6.2.N, 9.7.0.N,
# ...), so match on the project stem alone. 'cvista-' (hyphen) never matches the
# 'cvista_rendering' / 'cvista_io' underscore stems.
CORE=$(ls "$WD"/cvista-*.whl | head -1)
REND=$(ls "$WD"/cvista_rendering-*.whl | head -1)
IO=$(ls "$WD"/cvista_io-*.whl | head -1)
V=/tmp/venv-stack; rm -rf "$V"; "$PYBIN" -m venv "$V"

echo "=== 1) install CORE only (no deps) -> IO-free offline compute ==="
"$V/bin/pip" -q install --no-deps "$CORE"
LD_LIBRARY_PATH="$LDP" "$V/bin/python" - <<'PY'
import cvista
from cvista.vtkFiltersCore import vtkAppendPolyData
from cvista.vtkFiltersSources import vtkSphereSource
# Pure in-memory pipeline: core carries NO file IO.
s = vtkSphereSource(); s.Update()
ap = vtkAppendPolyData(); ap.AddInputData(s.GetOutput()); ap.Update()
print("  core offline pipeline OK, points:", ap.GetOutput().GetNumberOfPoints())
# PyVista reflects unstructured grids through the flat API. An unwrapped
# filter is absent from the index, so the exhaustive lookup below misses it.
append = cvista.vtkAppendFilter()
append.AddInputData(s.GetOutput())
append.Update()
grid = append.GetOutput()
reflect = cvista.vtkAxisAlignedReflectionFilter()
reflect.SetInputData(grid)
reflect.SetPlaneModeToXMin()
reflect.SetCopyInput(False)
reflect.Update()
reflected = reflect.GetOutput().GetPartitionAsDataObject(0, 0)
assert reflected.GetNumberOfCells() == grid.GetNumberOfCells() > 0
# PyVista uses the reversed winding, discarding the reflected coordinates.
before = grid.GetCell(0)
after = reflected.GetCell(0)
assert [after.GetPointId(i) for i in range(3)] == [before.GetPointId(i) for i in (0, 2, 1)]
print("  core unstructured grid reflection OK")
# Every IO module (and rendering) must be absent from core.
for absent in ("vtkRenderingCore", "vtkIOCore", "vtkIOXML", "vtkIOLegacy",
               "vtkIOImage", "vtkIOGeometry", "vtkIOPLY", "vtkIOExodus"):
    try:
        __import__("cvista." + absent)
        print(f"  *** {absent} present (unexpected in core-only) ***"); raise SystemExit(1)
    except ImportError:
        print(f"  {absent}: absent [OK]")
# Flat namespace: core classes resolve without naming the hosting module...
from cvista import vtkPolyData, vtkDecimatePro
print("  flat core resolve OK:", vtkPolyData().GetClassName(), vtkDecimatePro().GetClassName())
# ...and a missing tier's class raises the install hint, NOT a bare AttributeError.
for name, tier in (("vtkXMLPolyDataReader", "io"), ("vtkPolyDataMapper", "rendering")):
    try:
        getattr(cvista, name)
        print(f"  *** flat {name} resolved on core-only install ***"); raise SystemExit(1)
    except ImportError as e:
        assert f"cvista[{tier}]" in str(e), f"missing tier hint for {name}: {e}"
        print(f"  flat {name} -> install-hint ImportError naming {tier} tier [OK]")
PY

echo "=== 2) add IO tier -> every reader/writer works, core compute intact ==="
"$V/bin/pip" -q install --no-deps "$IO"
LD_LIBRARY_PATH="$LDP" "$V/bin/python" - <<'PY'
import tempfile
from cvista.vtkFiltersSources import vtkSphereSource
from cvista.vtkIOXML import vtkXMLPolyDataWriter, vtkXMLPolyDataReader
from cvista.vtkIOExodus import vtkExodusIIReader
from cvista.vtkImagingHybridIO import vtkSliceCubes  # relocated out of ImagingHybrid
s = vtkSphereSource(); s.Update()
f = tempfile.mktemp(suffix=".vtp")
w = vtkXMLPolyDataWriter(); w.SetFileName(f); w.SetInputData(s.GetOutput()); w.Write()
r = vtkXMLPolyDataReader(); r.SetFileName(f); r.Update()
print("  io tier XML round-trip OK, points:", r.GetOutput().GetNumberOfPoints())
print("  vtkExodusIIReader:", type(vtkExodusIIReader()).__name__, "[io tier OK, stacked on core]")
print("  vtkSliceCubes (relocated):", type(vtkSliceCubes()).__name__, "[io tier OK]")
# Flat namespace: the io class that raised on core-only now resolves.
from cvista import vtkXMLPolyDataReader as flat_reader
assert flat_reader is vtkXMLPolyDataReader
print("  flat vtkXMLPolyDataReader resolves after io install [OK]")
PY

echo "=== 3) add RENDERING tier -> imports (rendering depends on io underneath) ==="
"$V/bin/pip" -q install --no-deps "$REND"
LD_LIBRARY_PATH="$LDP" "$V/bin/python" - <<'PY'
import cvista.vtkRenderingCore as rc
print("  vtkRenderingCore import OK [rendering tier stacked]")
from cvista.vtkFiltersHybrid import vtkProcrustesAlignmentFilter
print("  core FiltersHybrid still importable after rendering add [OK]")
from cvista.vtkFiltersHybridRendering import vtkPolyDataSilhouette
print("  vtkPolyDataSilhouette (relocated) importable from rendering tier [OK]:", vtkPolyDataSilhouette().GetClassName())
# Rendering module that depends on io (scene export -> chemistry -> XML parser).
from cvista.vtkIOExport import vtkExporter
print("  vtkIOExport (rendering->io chain) importable [OK]")
# Flat namespace: with all tiers stacked every indexed name must resolve --
# the strongest guarantee the flat API offers, checked exhaustively.
from cvista import _class_index, vtkPolyDataMapper
print("  flat vtkPolyDataMapper resolves after rendering install [OK]")
import cvista
# Names hosted by a WRAPPED module must all resolve once every tier is stacked --
# that is the flat namespace's guarantee, and this is where it is enforced.
#
# Pure-Python helpers (dotted module names: util.*, numpy_interface.*) are only
# REPORTED. They carry optional third-party deps -- numpy, xarray/cftime -- which
# these wheels deliberately do not vendor and which this venv installs with
# --no-deps, so they are legitimately absent here. Note the split cannot be made
# by sniffing the error text: util.pickle_support catches its own numpy failure
# and re-raises a bare ImportError with no `name` set, so the hosting module is
# the only reliable signal.
hard, soft = [], []
for _name, _mod in _class_index.INDEX.items():
    try:
        getattr(cvista, _name)
    except Exception as e:  # noqa: BLE001
        (soft if "." in _mod else hard).append((_name, _mod, repr(e)[:120]))
if soft:
    print(f"  {len(soft)} helper name(s) unavailable, optional deps not installed (OK): "
          f"{sorted({m for _, m, _ in soft})}")
if hard:
    print(f"  *** {len(hard)} indexed names failed to resolve, first 10: {hard[:10]} ***")
    raise SystemExit(1)
print(f"  flat index exhaustive resolve: {len(_class_index.INDEX) - len(soft)} names [OK]")
PY
echo "=== 4) rendering WITHOUT io -> core render OK, bridge modules hint io ==="
# Optional-io: a fresh venv with core + rendering but NO io. The core renderer
# must import and instantiate; only the bridge modules that link the io tier
# (scene import/export, molecule rendering) may fail, and they must fail with
# the install-cvista[io] hint via the flat namespace, never a bare crash.
V2=/tmp/venv-noio; rm -rf "$V2"; "$PYBIN" -m venv "$V2"
"$V2/bin/pip" -q install --no-deps "$CORE" "$REND"
LD_LIBRARY_PATH="$LDP" "$V2/bin/python" - <<'PY'
import cvista
from cvista import _class_index
# Core rendering: import and instantiate with no io tier present.
import cvista.vtkRenderingCore  # noqa: F401
from cvista import vtkPolyDataMapper, vtkRenderer, vtkActor
print("  core render classes OK without io:",
      vtkPolyDataMapper().GetClassName(), vtkRenderer().GetClassName(), vtkActor().GetClassName())
# A bridge module (rendering tier, but links the io tier's libvtkIO) must not
# import while io is absent.
try:
    import cvista.vtkIOExport  # noqa: F401
    print("  *** cvista.vtkIOExport imported without io tier (unexpected) ***"); raise SystemExit(1)
except ImportError:
    print("  cvista.vtkIOExport raises ImportError without io tier [OK]")
# Flat namespace: every indexed name whose hosting module needs the io tier must
# raise the install-io hint (the (a2) cross-tier-lib branch), not a bare crash or
# a wrong-tier hint. Probe the names the index maps to the bridge modules.
BRIDGE_MODS = {"vtkIOExport", "vtkIOImport", "vtkIOExportGL2PS",
               "vtkDomainsChemistry", "vtkDomainsChemistryOpenGL2",
               "vtkRenderingGL2PSOpenGL2"}
probed = 0
for _name, _mod in _class_index.INDEX.items():
    if _mod not in BRIDGE_MODS:
        continue
    try:
        getattr(cvista, _name)
    except ImportError as e:
        assert "cvista[io]" in str(e), f"bridge {_name} ({_mod}) missing io hint: {e}"
        probed += 1
    else:
        # A bridge class that happens to be a re-export resolvable from a loaded
        # module is fine; it just does not exercise the hint.
        pass
if probed == 0:
    print("  *** no bridge name raised the io hint (index/tier mismatch) ***"); raise SystemExit(1)
print(f"  {probed} bridge name(s) -> install-io hint via flat namespace [OK]")
# Non-bridge rendering names must still resolve with io absent.
from cvista import vtkOpenGLRenderer  # noqa: F401
print("  vtkOpenGLRenderer resolves without io [OK]")
PY

echo "=== STACKING VALIDATED ==="
