{
  inputs = {
    nixpkgs.url = "nixpkgs/nixos-unstable";
  };
  outputs = { self, nixpkgs }: let
    pkgname = "unicorn-scribbles-font";
    forAllSystems = with nixpkgs.lib; f: foldAttrs mergeAttrs { }
      (map (s: { ${s} = f s; }) systems.flakeExposed);
  in {
    packages = forAllSystems (system: let
      getName = let
        parse = drv: (builtins.parseDrvName drv).name;
      in x:
        if builtins.isString x
        then parse x
        else x.pname or (parse x.name);
      pkgs = import nixpkgs {
        system = system;
	config.allowUnfreePredicate = pkg: getName pkg == "unicorn-scribbles-font";
      };
    in rec {
      unicorn-scribbles-font = pkgs.stdenv.mkDerivation {
        name = pkgname;
        version = "1.0.0";
        src = pkgs.fetchzip {
          name = pkgname;
          url = "https://dl.dafont.com/dl/?f=unicorn_scribbles";
          extension = "zip";
          stripRoot = false;
          hash = "sha256-tr57tk/yzu0mDYGYoy+CpenRQG4dlbV6SaYP/8H2GBg=";
        };
        nativeBuildInputs = [ (pkgs.python3.withPackages (p: [ p.fonttools ])) ];
        scale = "1.25";
        # Drawn as unrecognizable doodles; without them apps fall back to another font.
        dropCharacters = "{}§¶¤«»‹›";
        buildScript = pkgs.writeText "build-font.py" ''
          import os
          import sys
          from fontTools import subset
          from fontTools.ttLib import TTFont
          from fontTools.ttLib.scaleUpem import scale_upem

          source, target = sys.argv[1:]
          font = TTFont(source)

          # Hinting instructions only suit the original size.
          options = subset.Options(
              layout_features=["*"], name_IDs=["*"], name_languages=["*"],
              notdef_outline=True, glyph_names=True, hinting=False,
          )
          subsetter = subset.Subsetter(options)
          dropped = {ord(c) for c in os.environ["dropCharacters"]}
          subsetter.populate(unicodes=set(font.getBestCmap()) - dropped)
          subsetter.subset(font)

          # Line metrics keep their original values, so lines don't get taller.
          line_metrics = {
              "hhea": ["ascent", "descent", "lineGap"],
              "OS/2": ["sTypoAscender", "sTypoDescender", "sTypoLineGap",
                       "usWinAscent", "usWinDescent"],
              "post": ["underlinePosition", "underlineThickness"],
          }
          original = [(font[table], field, getattr(font[table], field))
                      for table, fields in line_metrics.items() for field in fields]

          # Scaling to a larger em and then declaring the old em enlarges the glyphs.
          em = font["head"].unitsPerEm
          scale_upem(font, round(em * float(os.environ["scale"])))
          font["head"].unitsPerEm = em
          for table, field, value in original:
              setattr(table, field, value)

          font.save(target)
        '';
        installPhase = ''
          runHook preInstall
          mkdir -p $out/share/fonts
          python3 $buildScript "Unicorn Scribbles.otf" $out/share/fonts/unicorn-scribbles.ttf
          runHook postInstall
        '';
        meta = {
          homepage = "https://www.dafont.com/unicorn-scribbles.font";
          description = "A typeface specially designed for user interfaces";
          license = nixpkgs.lib.licenses.unfree;
          platforms = nixpkgs.lib.platforms.all;
        };
      };
      default = unicorn-scribbles-font;
    });
  };
}

