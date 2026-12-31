# Bash completion for zap (zap-next)

_zap_completions() {
    local cur prev first
    COMPREPLY=()
    cur="${COMP_WORDS[COMP_CWORD]}"
    prev="${COMP_WORDS[COMP_CWORD-1]}"
    first="${COMP_WORDS[1]:-}"

    local opts="-S -Ss -Si -Sp -Syu -Syua -Sua -Qu -Qua -Qur -Yc -Sc -Scc -G -Gp -Rns -Qm -Qs -Qi app --help --version --aur --repo --appimage --devel --nodevel --refresh-index --no-tmpfs --no-fast-pkg --ccache --sccache --mold --needed --noconfirm --clean --timings"

    if [[ $COMP_CWORD -eq 1 ]]; then
        COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
        return 0
    fi

    if [[ "$first" == "app" || "$first" == "appimage" ]]; then
        if [[ $COMP_CWORD -eq 2 ]]; then
            COMPREPLY=( $(compgen -W "search install list info update remove sync doctor" -- "$cur") )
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
