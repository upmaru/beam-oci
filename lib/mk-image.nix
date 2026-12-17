{
  pkgs,
  nix2container,
  launcher,
}:

let
  inherit (pkgs) lib;

  # Normalize env argument: accept either a list of "KEY=VALUE" strings
  # or an attribute set { KEY = "VALUE"; }.
  normalizeEnv =
    env:
    if builtins.isAttrs env then
      lib.mapAttrsToList (k: v: "${k}=${toString v}") env
    else
      env;

  # Merge default env entries with user-supplied env entries so user keys win.
  mergeEnv =
    defaults: overrides:
    let
      parseKey = s: builtins.head (lib.splitString "=" s);
      overrideKeys = map parseKey overrides;
      filteredDefaults = builtins.filter (entry: !(builtins.elem (parseKey entry) overrideKeys)) defaults;
    in
    filteredDefaults ++ overrides;

  # Resolve a package to its shared-library output when available so callers can
  # pass `pkgs.openssl` or `pkgs.libsodium` without pulling bin/perl/bash tools.
  toLibPkg = pkg: lib.getLib pkg;
in
{
  name,
  tag ? "latest",
  release,
  releaseName ? null,
  releaseRoot ? "/app",
  releaseTmp ? null,
  extraLibs ? [ ],
  entrypoint ? [ "/bin/hako" ],
  cmd ? [ "start" ],
  env ? [ ],
  ports ? [ 4000 ],
  exposedPorts ? null,
  user ? "app",
  group ? "app",
  uid ? 1001,
  gid ? 1001,
  workingDir ? releaseRoot,
  labels ? { },
  maxLayers ? 100,
  stripReleaseShellScripts ? true,
}:
assert lib.assertMsg (uid != 0 && gid != 0)
  "hako mkImage requires a non-root uid and gid (got ${toString uid}:${toString gid})";
let
  resolvedReleaseTmp =
    if releaseTmp != null then
      releaseTmp
    else if releaseName != null then
      "/tmp/${releaseName}"
    else
      "/tmp/hako";

  # Minimal /etc files and CA bundle.
  rootfsBase = pkgs.runCommand "hako-rootfs-base" { } ''
    mkdir -p $out/etc/ssl/certs

    cat > $out/etc/passwd <<'EOF'
    root:x:0:0:root:/root:/sbin/nologin
    ${user}:x:${toString uid}:${toString gid}:${user}:${workingDir}:/sbin/nologin
    EOF

    cat > $out/etc/group <<'EOF'
    root:x:0:
    ${group}:x:${toString gid}:
    EOF

    cat > $out/etc/nsswitch.conf <<'EOF'
    passwd: files
    group: files
    hosts: files dns
    networks: files
    protocols: files
    services: files
    EOF

    cp ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt $out/etc/ssl/certs/ca-certificates.crt
    ln -s ca-certificates.crt $out/etc/ssl/certs/ca-bundle.crt
    cp ${pkgs.iana-etc}/etc/services $out/etc/services
    cp ${pkgs.iana-etc}/etc/protocols $out/etc/protocols
  '';

  # Writable /tmp and /var/tmp directories (mode 1777) for non-root containers.
  tmpDirs = pkgs.runCommand "hako-tmp-dirs" { } ''
    mkdir -p $out/tmp $out/var/tmp
  '';

  # Core runtime libraries always present in the shared base layer.
  coreLibs = [
    (lib.getLib pkgs.glibc)
    (lib.getLib pkgs.stdenv.cc.cc.lib)
    (lib.getLib pkgs.ncurses)
    (lib.getLib pkgs.zlib)
  ];

  # Base runtime layer: glibc (with NSS DNS libs), libstdc++/libgcc, cacert,
  # tzdata, and minimal /etc + writable /tmp. Stable across application deploys.
  baseLayer = nix2container.buildLayer {
    copyToRoot = [
      rootfsBase
      tmpDirs
    ];
    deps = coreLibs ++ [
      pkgs.cacert
      pkgs.tzdata
      pkgs.iana-etc
    ];
    perms = [
      {
        path = tmpDirs;
        regex = ".*tmp$";
        mode = "1777";
        uid = 0;
        gid = 0;
      }
    ];
  };

  # Launcher layer: /bin/hako dynamically linked against Nix glibc.
  launcherRoot = pkgs.runCommand "hako-launcher-root" { } ''
    mkdir -p $out/bin
    cp ${launcher}/bin/hako $out/bin/hako
    chmod 0555 $out/bin/hako
  '';

  launcherLayer = nix2container.buildLayer {
    copyToRoot = [ launcherRoot ];
    layers = [ baseLayer ];
  };

  resolvedExtraLibs = map toLibPkg extraLibs;

  extraLibsLayer = nix2container.buildLayer {
    deps = resolvedExtraLibs;
    layers = [ baseLayer ];
  };

  # Copy the Mix release into releaseRoot and optionally strip unused POSIX
  # shell wrapper scripts inside erts-*/bin/ so bash is not pulled into the
  # Nix store closure.
  cleanRelRoot = lib.removePrefix "/" releaseRoot;

  appRoot = pkgs.runCommand "hako-app-root" { } ''
    mkdir -p "$out/${cleanRelRoot}"
    cp -a "${release}/." "$out/${cleanRelRoot}/"
    chmod -R u+w "$out/${cleanRelRoot}"
    ${lib.optionalString stripReleaseShellScripts ''
      for erts_bin in "$out/${cleanRelRoot}"/erts-*/bin; do
        if [ -d "$erts_bin" ]; then
          rm -f \
            "$erts_bin/erl" "$erts_bin/erl.src" \
            "$erts_bin/start" "$erts_bin/start.src" \
            "$erts_bin/start_erl" "$erts_bin/start_erl.src"
        fi
      done
    ''}
  '';

  extraLibPath = lib.makeLibraryPath resolvedExtraLibs;

  defaultEnv =
    [
      "RELEASE_ROOT=${releaseRoot}"
      "RELEASE_TMP=${resolvedReleaseTmp}"
      "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"
      "TZDIR=${pkgs.tzdata}/share/zoneinfo"
      "LANG=C.UTF-8"
      "LC_ALL=C.UTF-8"
      "HOME=/tmp"
    ]
    ++ lib.optional (releaseName != null) "RELEASE_NAME=${releaseName}"
    ++ lib.optional (extraLibPath != "") "LD_LIBRARY_PATH=${extraLibPath}";

  finalEnv = mergeEnv defaultEnv (normalizeEnv env);

  finalExposedPorts =
    if exposedPorts != null then
      exposedPorts
    else
      builtins.listToAttrs (
        map (p: {
          name = "${toString p}/tcp";
          value = { };
        }) ports
      );

  imageLayers =
    [
      baseLayer
      launcherLayer
    ]
    ++ lib.optional (resolvedExtraLibs != [ ]) extraLibsLayer;
in
nix2container.buildImage {
  inherit name tag maxLayers;
  layers = imageLayers;
  copyToRoot = [ appRoot ];
  perms = [
    {
      path = appRoot;
      regex = ".*";
      uid = uid;
      gid = gid;
      uname = user;
      gname = group;
    }
  ];
  config = {
    Entrypoint = entrypoint;
    Cmd = cmd;
    User = "${toString uid}:${toString gid}";
    WorkingDir = workingDir;
    Env = finalEnv;
    ExposedPorts = finalExposedPorts;
  }
  // lib.optionalAttrs (labels != { }) {
    Labels = labels;
  };
}
