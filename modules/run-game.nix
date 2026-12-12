{ runCommandLocal, src }:
runCommandLocal "run-game" { meta.mainProgram = "run-game"; } ''
  mkdir -p $out/bin
  ln -s ${src}/bin/run-game $out/bin/run-game
  # "Open with" entries for game folders and files, starting this package's run-game.
  HOME=$TMPDIR ${src}/bin/run-game --desktop-entries $out/share/applications --launcher $out/bin/run-game
''
