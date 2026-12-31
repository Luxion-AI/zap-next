# Bash completion for zap (zap-next v0.5.5)

_zap_completions() {
    local cur first
    COMPREPLY=()
    cur="${COMP_WORDS[COMP_CWORD]}"
    first="${COMP_WORDS[1]:-}"

    local opts="app skill browse stats doctor config open news downgrade audit -S -Ss -Si -Sp -Syu -Syua -Sua -Qu -Qua -Qur -Qma -Bi -Ps -Yc -Sc -Scc -G -Gp -Gw -Rns -Qm -Qs -Qi --help --version --aur --repo --appimage --quiet --json --deep --dry-run --raw --sort= --limit= --devel --nodevel --refresh-index --no-tmpfs --no-fast-pkg --chroot --ccache --sccache --mold --needed --noconfirm --clean --timings --all --mark-read"

    if [[ $COMP_CWORD -eq 1 ]]; then
        COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
        return 0
    fi

    if [[ "$first" == "app" || "$first" == "appimage" ]]; then
        if [[ $COMP_CWORD -eq 2 ]]; then
            COMPREPLY=( $(compgen -W "search install list info run update rollback remove sync doctor" -- "$cur") )
            return 0
        fi
        COMPREPLY=( $(compgen -f -- "$cur") )
        return 0
    fi

    if [[ "$first" == "skill" || "$first" == "skills" ]]; then
        if [[ $COMP_CWORD -eq 2 ]]; then
            COMPREPLY=( $(compgen -W "sync search install list info scan update rollback remove targets link unlink doctor" -- "$cur") )
            return 0
        fi
        COMPREPLY=( $(compgen -W "--target=auto --target=all --target=agents --target=antigravity --target=gemini --target=opencode --target=claude --target=codex --target=cursor --target=windsurf --target=cline --target=roo --target=copilot --target=goose --target=amp --target=factory --target=kiro --target=trae --target=qwen --target=continue --skip-review --noconfirm --json --quiet" -- "$cur") )
        return 0
    fi

    if [[ "$cur" == -* ]]; then
        COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
        return 0
    fi
}

complete -F _zap_completions zap
