# shellcheck shell=bash

# Slurm command completions used for the tools from https://github.com/OleHolmNielsen/Slurm_tools
# Command completion: https://www.gnu.org/software/bash/manual/html_node/Programmable-Completion-Builtins.html

# This file may be sourced from /etc/profile by other shells (sh, ksh, zsh, ...).
# Return immediately unless this is an interactive bash shell,
# before any bash-specific syntax is parsed by a non-bash shell.
[ -n "${BASH_VERSION-}" ] || return 0
[ -n "${PS1-}" ] || return 0

# Enable shell options
shopt -s extglob
[ -r "${XDG_CONFIG_HOME:-$HOME/.config}/bash_completion" ] && \
	. "${XDG_CONFIG_HOME:-$HOME/.config}/bash_completion"
if shopt -q progcomp && [ -r /usr/share/bash-completion/completions/slurm_completion.sh ]
then
	# Source Slurm completion code.
	. /usr/share/bash-completion/completions/slurm_completion.sh
	# Slurm nodes hostlist completion handler (where -w/-N options are not used)
	#   (adapted from slurm_completion.sh)
	_hostlist() {
		local cur prev words cword split
		__slurm_compinit "$1" || return
		__slurm_log_info "$(__func__): prev='$prev' cur='$cur'"
		$split && return
		__slurm_compreply_list "$(__slurm_nodes)" "ALL" "true"
	}

	_slurm_tools_squeue() {
		_squeue squeue "$2" "$3"
	}

	_slurm_tools_sinfo() {
		_sinfo sinfo "$2" "$3"
	}

	# Add Slurm completion for these commands:

	complete -o nospace -F _slurm_tools_squeue pestat
	complete -o nospace -F _slurm_tools_squeue showpower
	complete -o nospace -F _slurm_tools_squeue showpower_nvidia
	complete -o nospace -F _slurm_tools_squeue showuserjobs
	complete -o nospace -F _slurm_tools_squeue jobnice
	complete -o nospace -F _slurm_tools_squeue showuserlimits
	complete -o nospace -F _slurm_tools_squeue showevents
	complete -o nospace -F _slurm_tools_squeue showjobreasons
	complete -o nospace -F _slurm_tools_squeue slurmusersettings

	complete -o nospace -F _slurm_tools_sinfo showpartitions
	complete -o nospace -F _slurm_tools_sinfo slurmacct
	complete -o nospace -F _slurm_tools_sinfo jobacctstats

	complete -o nospace -F _hostlist shownode
	complete -o nospace -F _hostlist sdrain
	complete -o nospace -F _hostlist sresume
	complete -o nospace -F _hostlist sreboot
	complete -o nospace -F _hostlist reserve_on_idle
	complete -o nospace -F _hostlist psnode
	complete -o nospace -F _hostlist spowerdown
	complete -o nospace -F _hostlist spowerup

	# slurm_tool: complete the subcommand, also after "watch"
	_slurm_tool() {
		local cur="${COMP_WORDS[COMP_CWORD]}" prev="${COMP_WORDS[COMP_CWORD-1]}"
		if [ "$COMP_CWORD" -eq 1 ] || { [ "$COMP_CWORD" -eq 2 ] && [[ $prev == @(w|watch) ]]; }
		then
			COMPREPLY=($(compgen -W "watch queue quick short shorter full qos top prio job steps history shares partitions nodes cpus features dead user version" -- "$cur"))
		fi
	}
	complete -F _slurm_tool slurm
fi
