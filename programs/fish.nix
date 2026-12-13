{
  enable = true;
  interactiveShellInit = ''
    set fish_greeting

    alias x='exit'

    abbr gl "git log --format='format:%Cblue%h %C(yellow)%aN %Cgreen%>(14)%ar %Creset%s'"
    abbr nld 'LD=$NIX_LD LD_LIBRARY_PATH=$NIX_LD_LIBRARY_PATH'
  '';
}
