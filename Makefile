PREFIX ?= /usr/local
BINDIR=$(PREFIX)/bin
SBINDIR=$(PREFIX)/sbin

pestat=pestat/pestat
slurm_tools_completion=bash-completion/slurm_tools_completion.sh

usertools=showuserjobs/showuserjobs showuserlimits/showuserlimits slurm_tool/slurm
accountingtools=slurmacct/slurmacct slurmacct/jobacctstats slurmacct/topreports slurmreportmonth/slurmreportmonth
slurmaccounttools=slurmaccounts/slurmaccounts slurmaccounts/slurmusersettings slurmaccounts/updateuserlimits slurmaccounts/slurmusertable \
		  slurmaccounts/showusertres slurmaccounts/showrecentusers slurmaccounts/showdeletedusers

jobtools=jobs/joblist jobs/psjob jobs/showjob jobs/showjobreasons jobs/jobinfo jobs/jobeff jobs/jobeff2
job_admintools=jobs/jobnice jobs/jobqos jobs/jobtimelimit jobs/notifybadjob jobs/sbadjobs jobs/schedjobs jobs/sratelimit jobs/warn_maxjobs

nodetools=nodes/psnode nodes/shownode nodes/showevents nodes/showpower nodes/showpower_nvidia
node_admintools=nodes/alive nodes/alive_bmc nodes/checktopology nodes/sdrain nodes/spowerdown nodes/spowerup nodes/reserve_on_idle nodes/sreboot nodes/sresume nodes/sversion \
	       	power_save/power_ipmi power_save/nodesuspend power_save/noderesume power_save/nodefailresume

partitiontools=partitions/showpartitions partitions/showhidden

install: ${pestat} ${usertools} ${jobtools} ${nodetools} ${partitiontools}
	for f in $^; do \
	  ln -sf "$(abspath $$f)" ${BINDIR}/; \
	done

install_admintools: ${job_admintools} ${node_admintools} ${accountingtools} ${slurmaccounttools}
	for f in $^; do \
	  ln -sf "$(abspath $$f)" ${SBINDIR}/; \
	done

# ${slurm_tools_completion}: /etc/profile.d/slurm_tools_completion.sh
/etc/profile.d/slurm_tools_completion.sh: ${slurm_tools_completion}
	ln -sf "$(abspath $^)" $@

all: /etc/profile.d/slurm_tools_completion.sh install install_admintools

