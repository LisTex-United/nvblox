#!/usr/bin/env bash
# Build a native aarch64 CUDA 13.1 / C++20 / sm_110 nvblox_torch wheel.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${OUT_DIR:-/tmp/nvblox_wheels}"
BUILD_DIR="${BUILD_DIR:-/tmp/nvblox_cmake_build}"
CUDA_ROOT="${CUDA_ROOT:-/usr/local/cuda-13.1}"
CUDA_ARCH="${CUDA_ARCH:-110}"
JOBS="${JOBS:-8}"

mkdir -p "$OUT_DIR" "$BUILD_DIR"

TORCH_CMAKE_PREFIX="$(python3 -c 'import torch.utils; print(torch.utils.cmake_prefix_path)')"
SITE_PKGS="$(python3 -c 'import pathlib, torch; print(pathlib.Path(torch.__file__).resolve().parent.parent)')"

SHIM_DIR="$(mktemp -d)"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$SHIM_DIR" "$STAGE_DIR"' EXIT

CUDNN_SO="$(find "$SITE_PKGS/nvidia" -name 'libcudnn.so.9' 2>/dev/null | head -n 1 || true)"
NVRTC_SO="$(find "$SITE_PKGS/nvidia" -name 'libnvrtc.so.13' 2>/dev/null | head -n 1 || true)"
if [[ -z "$CUDNN_SO" || -z "$NVRTC_SO" ]]; then
  echo "ERROR: Could not locate PyTorch libcudnn.so.9 or libnvrtc.so.13 under $SITE_PKGS/nvidia" >&2
  exit 1
fi
ln -sf "$CUDNN_SO" "$SHIM_DIR/libcudnn.so"

RPATH_LINKS=""
while IFS= read -r d; do
  RPATH_LINKS="${RPATH_LINKS} -Wl,-rpath-link,${d}"
done < <(find "$SITE_PKGS/nvidia" -maxdepth 2 -type d -name lib 2>/dev/null | sort)

cmake -S "$REPO_ROOT" -B "$BUILD_DIR" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_CUDA_ARCHITECTURES="$CUDA_ARCH" \
  -DCUDAToolkit_ROOT="$CUDA_ROOT" \
  -DCMAKE_CUDA_COMPILER="$CUDA_ROOT/bin/nvcc" \
  -DCMAKE_PREFIX_PATH="$TORCH_CMAKE_PREFIX" \
  -DCMAKE_SHARED_LINKER_FLAGS="-L$SHIM_DIR${RPATH_LINKS}" \
  -DCUDA_nvrtc_LIBRARY:FILEPATH="$NVRTC_SO" \
  -DBUILD_PYTORCH_WRAPPER=ON \
  -DBUILD_RENDERER=OFF \
  -DBUILD_TESTING=OFF \
  -DBUILD_BENCHMARKS=OFF \
  -DBUILD_EXPERIMENTS=OFF

cmake --build "$BUILD_DIR" --target nvblox_lib py_nvblox -j"$JOBS"

# Stage nvblox_torch outside the repo so .so symlinks remain clean in git
cp -a "$REPO_ROOT/nvblox_torch" "$STAGE_DIR/nvblox_torch"
mkdir -p "$STAGE_DIR/nvblox_torch/nvblox_torch/lib/nvblox" "$STAGE_DIR/nvblox_torch/nvblox_torch/lib/nvblox_torch/cpp"
rm -f "$STAGE_DIR/nvblox_torch/nvblox_torch/lib/nvblox/libnvblox_lib.so" \
      "$STAGE_DIR/nvblox_torch/nvblox_torch/lib/nvblox_torch/cpp/libpy_nvblox.so"
cp -L "$BUILD_DIR/nvblox/libnvblox_lib.so" "$STAGE_DIR/nvblox_torch/nvblox_torch/lib/nvblox/"
cp -L "$BUILD_DIR/nvblox_torch/cpp/libpy_nvblox.so" "$STAGE_DIR/nvblox_torch/nvblox_torch/lib/nvblox_torch/cpp/"

CUDA_VER="$(CUDA_ROOT="$CUDA_ROOT" python3 -c 'import os, re; m=re.search(r"cuda-([0-9]+\.[0-9]+)", os.environ["CUDA_ROOT"]); print(m.group(1) if m else "13.1")')"
CUDA_VERSION="$CUDA_VER" python3 -m pip wheel --no-build-isolation --no-deps -w "$OUT_DIR" "$STAGE_DIR/nvblox_torch"

# Retag py3-none-any -> cp312-cp312-linux_aarch64 (Root-Is-Purelib: false) and update RECORD
OUT_DIR="$OUT_DIR" python3 - <<'PY'
import base64, csv, hashlib, io, os, pathlib, sys, zipfile

out_dir = pathlib.Path(os.environ["OUT_DIR"])
py_tag = f"cp{sys.version_info.major}{sys.version_info.minor}"
tag = f"{py_tag}-{py_tag}-linux_aarch64"
candidates = sorted(out_dir.glob("nvblox_torch-*-py3-none-any.whl"))
if not candidates:
    raise SystemExit("No py3-none-any nvblox_torch wheel produced")
src = candidates[-1]
dst = src.with_name(src.name.replace("py3-none-any.whl", f"{tag}.whl"))

with zipfile.ZipFile(src, "r") as zin:
    items = [(info, zin.read(info.filename)) for info in zin.infolist()]

record_path = None
new_items = []
for info, data in items:
    if info.filename.endswith(".dist-info/WHEEL"):
        lines = []
        for ln in data.decode("utf-8").splitlines():
            if ln.startswith("Root-Is-Purelib:"):
                lines.append("Root-Is-Purelib: false")
            elif ln.startswith("Tag:"):
                lines.append(f"Tag: {tag}")
            else:
                lines.append(ln)
        data = ("\n".join(lines) + "\n").encode("utf-8")
    elif info.filename.endswith(".dist-info/RECORD"):
        record_path = info.filename
    new_items.append((info, data))

rec_buf = io.StringIO()
writer = csv.writer(rec_buf, lineterminator="\n")
for info, data in new_items:
    if info.filename == record_path:
        continue
    digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode("ascii")
    writer.writerow([info.filename, f"sha256={digest}", len(data)])
writer.writerow([record_path, "", ""])
rec_bytes = rec_buf.getvalue().encode("utf-8")

with zipfile.ZipFile(dst, "w", compression=zipfile.ZIP_DEFLATED) as zout:
    for info, data in new_items:
        zout.writestr(info, rec_bytes if info.filename == record_path else data)
src.unlink()
print("Built wheel:", dst)
print("SHA256:", hashlib.sha256(dst.read_bytes()).hexdigest())
PY
