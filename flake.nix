{
  description = "SBCL with native effect handlers: an overlay, a package and a development shell";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { self, nixpkgs }:
    let
      # x86_64-darwin is left out because nixpkgs marks its sbcl, which we use
      # as the bootstrap compiler, as broken there.
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # SB-EFFECTS is only built on Apple Silicon. Elsewhere make-config.sh
      # leaves the feature off and the result would be a plain SBCL.
      effectsSystems = [ "aarch64-darwin" ];

      # The release this branch forked from. Update it after merging upstream.
      baseVersion = "2.6.11";
    in
    {
      # Adds `sbclWithEffects`, which is used like the `sbcl` of nixpkgs:
      #
      #   nixpkgs.overlays = [ inputs.sbcl.overlays.default ];
      #   pkgs.sbclWithEffects.withPackages (ps: [ ps.alexandria ])
      overlays.default = final: prev: {
        sbclWithEffects = final.wrapLisp {
          pkg =
            (final.callPackage (final.path + "/pkgs/development/compilers/sbcl") {
              version = baseVersion;
              # nixpkgs bootstraps from ECL, which takes several times as long.
              bootstrapLisp = "${prev.lib.getExe prev.sbcl} --disable-debugger --no-userinit --no-sysinit";
            }).overrideAttrs
              (old: {
                src = self;

                # The mark-region collector cannot be combined with SB-EFFECTS.
                markRegionGC = false;

                # Keep the NIX_SBCL_DYNAMIC_SPACE_SIZE patch of nixpkgs. Its
                # companion that adds tests does not apply to this branch.
                patches = builtins.filter (p: prev.lib.hasSuffix "-feature.patch" (toString p)) old.patches;

                # There is no Git checkout in the sandbox to take a version from.
                postPatch = ''
                  echo '"${baseVersion}.effects-${
                    self.shortRev or self.dirtyShortRev or "dirty"
                  }"' > version.lisp-expr
                '';

                meta = old.meta // {
                  description = "Common Lisp compiler, with native effect handlers (SB-EFFECTS)";
                  platforms = effectsSystems;
                };
              });
          faslExt = "fasl";
          flags = [
            "--dynamic-space-size"
            "3000"
          ];
        };
      };

      packages = nixpkgs.lib.genAttrs effectsSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system}.extend self.overlays.default;
        in
        {
          inherit (pkgs) sbclWithEffects;
          default = pkgs.sbclWithEffects;
        }
      );

      devShells = forAllSystems (
        pkgs:
        let
          inherit (pkgs) lib stdenv;

          # Opened with dlopen() by sb-gmp, sb-mpfr and sb-capstone.
          # sb-capstone only ever looks for libcapstone.so, so it cannot load on macOS.
          foreignLibs = [
            pkgs.gmp
            pkgs.mpfr
          ]
          ++ lib.optional stdenv.hostPlatform.isLinux pkgs.capstone;

          mkSbclShell =
            extraPackages:
            pkgs.mkShell {
              packages = [
                pkgs.sbcl # the cross-compilation host; make.sh finds it on PATH
                pkgs.git # generate-version.sh
                pkgs.texinfo # makeinfo, for the info and HTML manuals
                pkgs.which
                pkgs.ps # run-program tests
              ]
              ++ lib.optionals stdenv.hostPlatform.isLinux [
                pkgs.gdb
                pkgs.strace
              ]
              ++ extraPackages;

              buildInputs = [ pkgs.zstd ] ++ foreignLibs; # zstd: --fancy

              # _FORTIFY_SOURCE warns on every file when building with -O0.
              hardeningDisable = [ "fortify" ];

              env = {
                # Let the built runtime dlopen() these by bare name. An rpath is
                # used rather than DYLD_LIBRARY_PATH because macOS strips DYLD_*
                # variables whenever a script goes through /bin/sh.
                NIX_LDFLAGS = toString (map (l: "-rpath ${lib.getLib l}/lib") foreignLibs);
              }
              // lib.optionalAttrs stdenv.hostPlatform.isLinux {
                # O_LARGEFILE is not found otherwise.
                NIX_CFLAGS_COMPILE = "-D_GNU_SOURCE";
              };

              shellHook = ''
                # Nix pins this to 1980. SBCL would record it as every source file's
                # timestamp, so the debugger would claim the files were modified, and
                # would also give every build the same build ID.
                unset SOURCE_DATE_EPOCH

                if [ ! -f version.lisp-expr ] && ! git describe --tags --match='sbcl*' >/dev/null 2>&1; then
                  echo "warning: no sbcl release tags found, so make.sh cannot work out a version. Run:" >&2
                  echo "  git fetch https://github.com/sbcl/sbcl.git 'refs/tags/sbcl*:refs/tags/sbcl*'" >&2
                fi
              '';
            };
        in
        {
          default = mkSbclShell [ ];

          # Adds TeX, for the PDF and PostScript manuals.
          docs = mkSbclShell [
            (pkgs.texliveBasic.withPackages (ps: [ ps.texinfo ]))
          ];
        }
      );

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
