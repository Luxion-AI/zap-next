# Bash completion for zap (zap-next v0.2.0)

_zap_completions() {
    local cur first
    COMPREPLY=()
    cur="${COMP_WORDS[COMP_CWORD]}"
    first="${COMP_WORDS[1]:-}"

    local opts="app browse stats doctor config open -S -Ss -Si -Sp -Syu -Syua -Sua -Qu -Qua -Qur -Qma -Bi -Ps -Yc -Sc -Scc -G -Gp -Gw -Rns -Qm -Qs -Qi --help --version --aur --repo --appimage --quiet --json --dry-run --raw --sort= --limit= --devel --nodevel --refresh-index --no-tmpfs --no-fast-pkg --ccache --sccache --mold --needed --noconfirm --clean --timings"

    if [[ $COMP_CWORD -eq 1 ]]; then
        COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
        return 0
    fi

    if [[ "$first" == "app" || "$first" == "appimage" ]]; then
        if [[ $COMP_CWORD -eq 2 ]]; then
            COMPREPLY=( $(compgen -W "search install list info run update remove sync doctor" -- "$cur") )
            return 0
        fi
        COMPREPLY=( $(compgen -f -- "$cur") )
        return 0
    fi

    if [[ "$cur" == -* ]]; then
        COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
        return 0
    fi
}

complete -F _zap_completions zap
