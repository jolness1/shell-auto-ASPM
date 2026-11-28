{
  lib,
  stdenv,
  makeWrapper,
  bash,
  coreutils,
  gawk,
  gnused,
  pciutils,
}:

stdenv.mkDerivation {
  pname = "autoaspm";
  version = "0.1";

  src = ../autoaspm.sh;

  nativeBuildInputs = [ makeWrapper ];

  dontUnpack = true;

  installPhase = ''
    runHook preInstall

    install -Dm755 $src $out/libexec/autoaspm/autoaspm.sh

    makeWrapper ${lib.getExe bash} "$out/bin/autoaspm" \
      --add-flags "$out/libexec/autoaspm/autoaspm.sh" \
      --prefix PATH : ${
        lib.makeBinPath [
          bash
          coreutils
          gawk
          gnused
          pciutils
        ]
      }

    runHook postInstall
  '';

  meta = {
    description = "Automatically enable ASPM on supported PCIe devices";
    homepage = "https://github.com/ljan/shell-auto-ASPM";
    license = lib.licenses.bsd3;
    platforms = lib.platforms.linux;
    mainProgram = "autoaspm";
  };
}
