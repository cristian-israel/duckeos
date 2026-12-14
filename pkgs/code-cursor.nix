{ lib
, stdenv
, fetchurl
, appimageTools
, ripgrep
, code-cursor
}:

let
  version = "3.34.14";
  sources = {
    x86_64-linux = {
      arch = "linux-x64";
      src = fetchurl {
        url = "https://downloads.cursor.com/production/7150af14776f93fecc5aa6e07b0ad37930f6e921/linux/x64/Cursor-3.34.14-x86_64.AppImage";
        hash = "sha256-ZCq1rtAbZUQUbthNllly/4x9Mj+FskNsL0QeXfCxVXE=";
      };
    };
    aarch64-linux = {
      arch = "linux-arm64";
      src = fetchurl {
        url = "https://downloads.cursor.com/production/7150af14776f93fecc5aa6e07b0ad37930f6e921/linux/arm64/Cursor-3.34.14-aarch64.AppImage";
        hash = "sha256-iLbiuAuxsxGaZ/2xtXhaIVNUOjPzm2tK5vC4JKqo3As=";
      };
    };
  };
  platform = sources.${stdenv.hostPlatform.system} or (throw "Plataforma não suportada pelo Cursor: ${stdenv.hostPlatform.system}");
in
code-cursor.overrideAttrs (oldAttrs: {
  inherit version;
  src = appimageTools.extract {
    pname = "cursor";
    inherit version;
    src = platform.src;
  };
  sourceRoot = "cursor-${version}-extracted/usr/share/cursor";

  # No Cursor 3.34+, o binário do ripgrep migrou de @vscode/ripgrep/bin/rg
  # para @cursor/ripgrep-<plataforma>/bin/rg.
  prePatch = (oldAttrs.prePatch or "") + ''
    mkdir -p resources/app/node_modules/@vscode/ripgrep/bin
    touch resources/app/node_modules/@vscode/ripgrep/bin/rg
  '';

  postPatch = (oldAttrs.postPatch or "") + ''
    if [ -d "resources/app/node_modules/@cursor/ripgrep-${platform.arch}/bin" ]; then
      ln -sf ${ripgrep}/bin/rg "resources/app/node_modules/@cursor/ripgrep-${platform.arch}/bin/rg"
    fi
  '';
})
