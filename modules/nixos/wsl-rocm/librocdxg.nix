# librocdxg (AMD ROCDXG): the user-mode bridge that lets ROCm reach a Radeon GPU from WSL2, through the Windows
# driver's /dev/dxg (DXCore). From its GitHub release `.deb`, pinned by hash; the source repository is deprecated
# (its code moved to ROCm/rocm-systems, projects/rocr-runtime/libhsakmt/src/dxg), and a source build needs the
# Windows SDK headers, so the release binary it is.
#
# How ROCm finds it (rocm-runtime 7.2.x, runtime/hsa-runtime/core/runtime/thunk_loader.cpp): with
# HSA_ENABLE_DXG_DETECTION=1 and /dev/dxg openable, the HSA runtime calls dlopen("librocdxg.so"), a bare name, so
# the dynamic loader's search path decides. librocdxg in turn dlopens "libdxcore.so", which the Windows host
# provides (/usr/lib/wsl/lib, linked into /run/opengl-driver/lib by NixOS-WSL's wsl.useWindowsDriver).
# ../wsl-rocm.nix sets up both.
#
# The library itself is MIT, but it statically links AMD's libthunk_proxy.a, which is under an AMD proprietary
# license that permits redistribution (LICENSE.md of the package): so the package counts as unfree, and the WSL
# configuration allows this one package by name.
#
# dids.conf is a supplemental PCI-id table (comments only as shipped); librocdxg reads it from <prefix>/share/rocdxg.
# To bump the pin, change `version` and `hash` together; the command below prints the new hash:
#   nix store prefetch-file --json https://github.com/ROCm/librocdxg/releases/download/v<version>/rocdxg-roct_<version>_amd64.deb
{
  lib,
  stdenv,
  fetchurl,
  dpkg,
  autoPatchelfHook,
}:
stdenv.mkDerivation rec {
  pname = "librocdxg";
  version = "1.2.2";

  src = fetchurl {
    url = "https://github.com/ROCm/librocdxg/releases/download/v${version}/rocdxg-roct_${version}_amd64.deb";
    hash = "sha256-KN7RJUgRGS66zh92wCJ1gBhK97J6skdfuXKClacC1UE=";
  };

  nativeBuildInputs = [dpkg autoPatchelfHook];
  # libstdc++ and libgcc_s; libdxcore.so is dlopened at run time from the Windows host, never linked.
  buildInputs = [stdenv.cc.cc.lib];

  unpackPhase = ''
    runHook preUnpack
    dpkg-deb -x $src .
    runHook postUnpack
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib $out/share/rocdxg $out/share/doc/rocdxg
    cp -P opt/rocm/lib/librocdxg.so* $out/lib/
    cp opt/rocm/share/rocdxg/dids.conf $out/share/rocdxg/
    cp opt/rocm/share/doc/rocdxg/LICENSE.md $out/share/doc/rocdxg/
    runHook postInstall
  '';

  meta = {
    description = "AMD ROCDXG: ROCm on WSL2 through the Windows GPU driver (prebuilt release)";
    homepage = "https://github.com/ROCm/librocdxg";
    license = [lib.licenses.mit lib.licenses.unfreeRedistributable];
    platforms = ["x86_64-linux"];
    sourceProvenance = [lib.sourceTypes.binaryNativeCode];
  };
}
