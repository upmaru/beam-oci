{
  description = "Shell-less glibc OCI image builder, Mix release hook, and Rust PID 1 launcher for Elixir/BEAM releases";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";
    nix2container.url = "github:nlewo/nix2container";
  };

  outputs =
    {
      self,
      nixpkgs,
      nix2container,
    }:
    let
      linuxSystems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      allSystems = linuxSystems ++ [
        "x86_64-darwin"
        "aarch64-darwin"
      ];

      forSystems =
        systems: f:
        nixpkgs.lib.genAttrs systems (
          system:
          f {
            inherit system;
            pkgs = import nixpkgs { inherit system; };
          }
        );

      mkLauncher =
        pkgs:
        pkgs.rustPlatform.buildRustPackage {
          pname = "hako";
          version = "0.1.0";
          src = pkgs.lib.cleanSourceWith {
            src = ./launcher;
            filter =
              path: type:
              let
                rel = pkgs.lib.removePrefix (toString ./launcher + "/") (toString path);
              in
              !(rel == "target" || pkgs.lib.hasPrefix "target/" rel);
          };
          cargoLock.lockFile = ./launcher/Cargo.lock;

          meta = with pkgs.lib; {
            description = "Shell-less glibc PID 1 launcher and HTTP healthcheck runner for Elixir Mix releases";
            homepage = "https://github.com/upmaru/hako";
            license = licenses.asl20;
            mainProgram = "hako";
          };
        };

      mkFixtureRelease =
        pkgs:
        let
          beamPkgs = pkgs.beamMinimal27Packages;
          hakoSrc = pkgs.lib.cleanSourceWith {
            src = ./.;
            filter =
              path: type:
              let
                rel = pkgs.lib.removePrefix (toString ./. + "/") (toString path);
              in
              (rel == "mix.exs"
                || rel == "mix.lock"
                || rel == "lib"
                || pkgs.lib.hasPrefix "lib/hako" rel
                || rel == "lib/hako.ex"
                || rel == "test"
                || pkgs.lib.hasPrefix "test/fixture_app" rel)
              && !(pkgs.lib.hasPrefix "test/fixture_app/_build" rel
                || pkgs.lib.hasPrefix "test/fixture_app/deps" rel);
          };
        in
        pkgs.stdenv.mkDerivation {
          pname = "hako-fixture-release";
          version = "0.1.0";
          src = hakoSrc;

          nativeBuildInputs = [
            beamPkgs.erlang
            beamPkgs.elixir
            beamPkgs.hex
          ];

          HOME = "/tmp";
          MIX_ENV = "prod";
          HEX_OFFLINE = "1";
          LANG = "C.UTF-8";
          LC_ALL = "C.UTF-8";

          buildPhase = ''
            runHook preBuild
            export MIX_HOME="$TMPDIR/mix"
            export HEX_HOME="$TMPDIR/hex"
            export ERL_LIBS="${beamPkgs.hex}/lib/erlang/lib''${ERL_LIBS:+:$ERL_LIBS}"
            mkdir -p "$MIX_HOME" "$HEX_HOME"

            # Build the fixture app release completely offline (only local path dep :hako).
            cd test/fixture_app
            mkdir -p priv
            erts_include="$(erl -noshell -eval 'io:format("~s/erts-~s/include", [code:root_dir(), erlang:system_info(version)]), init:stop().')"
            "$CC" -shared -fPIC -O2 -I"$erts_include" c_src/sodium_probe.c -ldl -o priv/sodium_probe.so
            mix compile
            mix release
            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall
            mkdir -p "$out"
            cp -a _build/prod/rel/fixture_app/. "$out/"
            runHook postInstall
          '';
        };
    in
    {
      packages = forSystems linuxSystems (
        { system, pkgs }:
        let
          launcher = mkLauncher pkgs;
          mkImage = import ./lib/mk-image.nix {
            inherit pkgs launcher;
            nix2container = nix2container.packages.${system}.nix2container;
          };
          fixture-release = mkFixtureRelease pkgs;
          fixture-image = mkImage {
            name = "hako-fixture";
            tag = "test";
            release = fixture-release;
            releaseName = "fixture_app";
            extraLibs = [
              pkgs.libsodium
              pkgs.openssl
            ];
            ports = [ 4000 ];
          };
          fixture-image-ci-override = mkImage {
            name = "hako-fixture";
            tag = "ci-override";
            release = fixture-release;
            releaseName = "fixture_app";
            extraLibs = [
              pkgs.libsodium
              pkgs.openssl
            ];
            ports = [ 4000 ];
            cmd = [
              "start"
              "--append-pre-start"
              "IO.puts(\"ci_extra_pre_start\")"
            ];
          };
        in
        {
          inherit
            launcher
            fixture-release
            fixture-image
            fixture-image-ci-override
            ;
          default = launcher;
        }
      );

      lib = forSystems linuxSystems (
        { system, pkgs }:
        {
          mkImage = import ./lib/mk-image.nix {
            inherit pkgs;
            nix2container = nix2container.packages.${system}.nix2container;
            launcher = self.packages.${system}.launcher;
          };
        }
      );

      devShells = forSystems allSystems (
        { pkgs, ... }:
        let
          beamPkgs = pkgs.beamMinimal27Packages;
        in
        {
          default = pkgs.mkShell {
            packages = [
              beamPkgs.erlang
              beamPkgs.elixir
              pkgs.rustc
              pkgs.cargo
              pkgs.git
              pkgs.jq
              pkgs.curl
              pkgs.cacert
            ];
          };
        }
      );

      checks = forSystems linuxSystems (
        { system, pkgs }:
        let
          launcher = self.packages.${system}.launcher;
          fixtureImage = self.packages.${system}.fixture-image;
          fixtureImageCi = self.packages.${system}.fixture-image-ci-override;
        in
        {
          launcher-glibc = pkgs.runCommand "hako-launcher-glibc-check" {
            nativeBuildInputs = [ pkgs.glibc.bin ];
          } ''
            ldd_out="$(ldd ${launcher}/bin/hako)"
            echo "$ldd_out"

            echo "$ldd_out" | grep -q 'libc\.so\.6' || {
              echo "ERROR: /bin/hako is not dynamically linked against glibc (libc.so.6)" >&2
              exit 1
            }

            if echo "$ldd_out" | grep -qi 'musl'; then
              echo "ERROR: /bin/hako links against musl" >&2
              exit 1
            fi

            # Every resolved shared library must come from the Nix store.
            echo "$ldd_out" | awk '/=>/ && $3 != "" { print $3 }' | while read -r libpath; do
              case "$libpath" in
                /nix/store/*) ;;
                *)
                  echo "ERROR: unexpected non-Nix library dependency: $libpath" >&2
                  exit 1
                  ;;
              esac
            done

            touch "$out"
          '';

          fixture-image-audit = pkgs.runCommand "hako-fixture-image-audit" {
            nativeBuildInputs = [ pkgs.jq pkgs.findutils pkgs.glibc.bin ];
          } ''
            img="${fixtureImage}"
            ci_img="${fixtureImageCi}"

            # 1. Verify OCI config fields
            jq -e '
              ."image-config".Entrypoint == ["/bin/hako"]
              and ."image-config".Cmd == ["start"]
              and ."image-config".User == "1001:1001"
              and ."image-config".WorkingDir == "/app"
              and (."image-config".ExposedPorts | has("4000/tcp"))
              and (."image-config".Env | any(. == "RELEASE_ROOT=/app"))
              and (."image-config".Env | any(. == "RELEASE_NAME=fixture_app"))
              and (."image-config".Env | any(. == "RELEASE_TMP=/tmp/fixture_app"))
              and (."image-config".Env | any(. == "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"))
              and (."image-config".Env | any(startswith("TZDIR=")))
              and (."image-config".Env | any(startswith("LD_LIBRARY_PATH=")))
            ' "$img" >/dev/null

            # 2. Verify layer reuse between default image and CI cmd-override variant
            diff -u \
              <(jq -S '[.layers[].digest]' "$img") \
              <(jq -S '[.layers[].digest]' "$ci_img")

            # 3. Verify zero /bin/sh, bash, apk, apt, curl, musl, or nix binaries/paths in any layer
            paths="$(jq -r '.layers[] | (.paths[]?.path // empty)' "$img")"
            echo "=== OCI layer store paths ==="
            echo "$paths"

            for p in $paths; do
              base="$(basename "$p")"
              case "$base" in
                *bash*|*busybox*|*apk*|*apt*|*curl*|*musl*|*nix-2*|*lix-*)
                  echo "ERROR: forbidden package in OCI image closure: $p" >&2
                  exit 1
                  ;;
              esac
              for forbidden in bin/sh bin/bash bin/apk bin/apt bin/apt-get bin/curl bin/nix usr/bin/curl; do
                if [ -e "$p/$forbidden" ]; then
                  echo "ERROR: forbidden executable $p/$forbidden found in OCI layer" >&2
                  exit 1
                fi
              done
            done

            # 4. Verify copyTo daemonless push script exists
            test -x "${fixtureImage.copyTo}/bin/copy-to"

            # 5. Verify libsodium and glibc NSS DNS libs exist and dynamically resolve cleanly
            test -f "${pkgs.lib.getLib pkgs.glibc}/lib/libnss_dns.so.2"
            test -f "${pkgs.lib.getLib pkgs.glibc}/lib/libresolv.so.2"
            libsodium_so="$(find "${pkgs.lib.getLib pkgs.libsodium}/lib" -maxdepth 1 -name 'libsodium.so*' -type f | head -n1)"
            test -n "$libsodium_so"
            ldd "$libsodium_so" | grep -q 'libc\.so\.6'
            ! ldd "$libsodium_so" | grep -q 'not found'

            touch "$out"
          '';
        }
      );
    };
}
