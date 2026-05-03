{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
  ninja,
  python3,
  pkg-config,
  makeWrapper,
  copyDesktopItems,
  makeDesktopItem,
  buildDotnetModule,
  dotnetCorePackages,
  libGL,
  libGLU,
  xorg,
  gtk3,
  libpulseaudio,
  openal,
  libpng,
  zlib,
  zenity,
  wayland,
  wayland-scanner,
  wayland-protocols,
  libxkbcommon,
  libdecor,
}:

let
  version = "1.80.2";

  src = fetchFromGitHub {
    owner = "effekseer";
    repo = "Effekseer";
    rev = "656cb0a328cef633457d311a090e2cdbeee958fc";
    fetchSubmodules = true;
    hash = "sha256-OkBH6RVIeNwM2Hi5YR9VNmOXiZyAoDbP+eKdzD4aTQ0=";
  };

  runtimeLibs = [
    libGL
    libGLU
    gtk3
    libpulseaudio
    openal
    xorg.libX11
    xorg.libXrandr
    xorg.libXi
    wayland
    libxkbcommon
  ];

  # C++ libraries and tools (libViewer.so, material editor, resource converter)
  effekseer-native = stdenv.mkDerivation {
    pname = "effekseer-native";
    inherit version src;

    nativeBuildInputs = [
      cmake
      ninja
      python3
      pkg-config
      makeWrapper
      wayland-scanner
    ];

    buildInputs = [
      libGL
      libGLU
      xorg.libX11
      xorg.libXrandr
      xorg.libXi
      xorg.libxcb
      xorg.libXcursor
      xorg.libXinerama
      gtk3
      libpulseaudio
      openal
      libpng
      zlib
      zlib.static
      zenity
      wayland
      wayland-protocols
      libxkbcommon
      libdecor
    ];

    cmakeFlags = [
      "-DBUILD_VIEWER=ON"
      "-DBUILD_EDITOR=OFF"
      "-DBUILD_EXAMPLES=OFF"
      "-DBUILD_TEST=OFF"
      "-DBUILD_GL=ON"
      "-DBUILD_VULKAN=OFF"
    ];

    # ExternalProjects install to lib64/ on 64-bit but cmake links against lib/
    preBuild = ''
      for dir in glfw zlib libpng libgd; do
        export NIX_LDFLAGS="$NIX_LDFLAGS -L$NIX_BUILD_TOP/source/build/ThirdParty/Install/$dir/lib64"
      done
    '';

    installPhase = ''
      runHook preInstall

      mkdir -p $out/bin $out/lib $out/share/effekseer

      cd $NIX_BUILD_TOP/source/Dev/release

      if [ -f EffekseerMaterialEditor ]; then
        cp EffekseerMaterialEditor $out/bin/effekseer-material-editor
      fi

      find . -maxdepth 1 -name '*.so' -exec cp {} $out/lib/ \;

      if [ -d tools ]; then
        for f in tools/*; do
          if [[ "$f" == *.so ]]; then
            cp "$f" $out/lib/
          else
            cp "$f" $out/bin/
          fi
        done
      fi

      if [ -d resources ]; then
        cp -r resources $out/share/effekseer/
      fi

      for bin in $out/bin/*; do
        [ -f "$bin" ] && [ -x "$bin" ] && wrapProgram "$bin" \
          --prefix PATH : ${lib.makeBinPath [ zenity ]} \
          --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtimeLibs}:$out/lib
      done

      runHook postInstall
    '';
  };

in
# .NET GUI editor -- loads libViewer.so from effekseer-native at runtime
buildDotnetModule {
  pname = "effekseer";
  inherit version src;

  projectFile = "Dev/Editor/Effekseer/Effekseer.csproj";
  nugetDeps = ./nuget-deps.json;

  dotnet-sdk = dotnetCorePackages.sdk_9_0;
  dotnet-runtime = dotnetCorePackages.runtime_9_0;

  dotnetFlags = [ "-p:Platform=x64" ];
  selfContainedBuild = false;

  runtimeDeps = runtimeLibs;

  nativeBuildInputs = [ copyDesktopItems ];

  postPatch = ''
    # Remove the custom OutputPath that breaks runtimeconfig.json placement
    for csproj in Dev/Editor/Effekseer/Effekseer.csproj \
                  Dev/Editor/EffekseerCoreGUI/EffekseerCoreGUI.csproj \
                  Dev/Editor/EffekseerCore/EffekseerCore.csproj; do
      sed -i '/<OutputPath>/d' "$csproj"
      sed -i '/<AppendTargetFrameworkToOutputPath>/d' "$csproj"
    done

    # Patch all GetEntryDirectory methods to respect EFFEKSEER_CONFIG_DIR env var
    # so writable config/scripts can live outside the read-only Nix store.
    # There are two copies: Core.cs and GUI/Manager.cs
    for src in Dev/Editor/EffekseerCore/Core.cs \
               Dev/Editor/EffekseerCoreGUI/GUI/Manager.cs; do
      substituteInPlace "$src" \
        --replace-fail \
          'public static string GetEntryDirectory()
		{
			var myAssembly = System.Reflection.Assembly.GetEntryAssembly();
			string path = myAssembly.Location;
			var dir = System.IO.Path.GetDirectoryName(path);' \
          'public static string GetEntryDirectory()
		{
			var envDir = System.Environment.GetEnvironmentVariable("EFFEKSEER_CONFIG_DIR");
			if (!string.IsNullOrEmpty(envDir)) return envDir;
			var myAssembly = System.Reflection.Assembly.GetEntryAssembly();
			string path = myAssembly.Location;
			var dir = System.IO.Path.GetDirectoryName(path);'
    done
  '';

  postInstall = ''
    # Copy native C++ libraries alongside the editor
    cp ${effekseer-native}/lib/*.so $out/lib/effekseer/

    # Copy resources
    if [ -d ${effekseer-native}/share/effekseer/resources ]; then
      cp -r ${effekseer-native}/share/effekseer/resources $out/lib/effekseer/
    fi

    # Install the standalone C++ tools
    mkdir -p $out/bin
    for bin in ${effekseer-native}/bin/*; do
      ln -s "$bin" $out/bin/
    done

    # Wrapper for the GUI editor.
    # Sets up a writable config dir and symlinks resources into it, then
    # sets EFFEKSEER_CONFIG_DIR so the patched GetEntryDirectory() uses it.
    makeWrapper "$out/lib/effekseer/Effekseer" "$out/bin/Effekseer" \
      --prefix PATH : ${lib.makeBinPath [ zenity ]} \
      --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtimeLibs}:$out/lib/effekseer \
      --set DOTNET_ROOT "${dotnetCorePackages.runtime_9_0}/share/dotnet" \
      --run '
        _cfgdir="''${EFFEKSEER_CONFIG_DIR:-''${XDG_DATA_HOME:-$HOME/.local/share}/effekseer}"
        mkdir -p "$_cfgdir/scripts"/{import,export,command,selected}
        ln -sfn "'"$out/lib/effekseer/resources"'" "$_cfgdir/resources"
        export EFFEKSEER_CONFIG_DIR="$_cfgdir"
      '

    # Install icon
    install -Dm644 Resource/Logo/icon256.png \
      $out/share/icons/hicolor/256x256/apps/effekseer.png
  '';

  desktopItems = [
    (makeDesktopItem {
      name = "effekseer";
      desktopName = "Effekseer";
      comment = "Particle effect creation tool";
      exec = "Effekseer";
      icon = "effekseer";
      categories = [ "Graphics" "3DGraphics" ];
      mimeTypes = [ "application/x-effekseer" ];
    })
  ];

  makeWrapperArgs = [
    "--prefix PATH : ${lib.makeBinPath [ zenity ]}"
  ];

  # We create our own wrapper below since we need --run for setup logic
  executables = [ ];

  meta = with lib; {
    description = "Particle effect creation tool and runtime library";
    homepage = "https://effekseer.github.io/en/";
    license = licenses.mit;
    platforms = platforms.linux;
    mainProgram = "Effekseer";
  };
}
