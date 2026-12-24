#!/bin/bash

#
##
### Environment and Bash sanity.
##
#
if [[ "${BASH_VERSINFO[0]}" -lt 4 ]]
then
	echo "Sorry, you need at least bash 4.x to use ${0}." >&2
	exit 1
fi

set -e # Exit if any subcommand or pipeline returns a non-zero exit status.
set -u # Raise exception if variable is unbound. Combined with set -e will halt execution when an unbound variable is encountered.

umask 0027

# Env vars.
export TMPDIR="${TMPDIR:-/tmp}" # Default to /tmp if $TMPDIR was not defined.
SCRIPT_NAME="$(basename "${0}")"
SCRIPT_NAME="${SCRIPT_NAME%.*sh}"
INSTALLATION_DIR="$(cd -P "$(dirname "${0}")/.." && pwd)"
LIB_DIR="${INSTALLATION_DIR}/lib"
CFG_DIR="${INSTALLATION_DIR}/etc"
HOSTNAME_SHORT="$(hostname -s)"

#
##
### Functions.
##
#

if [[ -f "${LIB_DIR}/sharedFunctions.bash" && -r "${LIB_DIR}/sharedFunctions.bash" ]]
then
	# shellcheck source=lib/sharedFunctions.bash
	source "${LIB_DIR}/sharedFunctions.bash"
else
	printf '%s\n' "FATAL: cannot find or cannot access sharedFunctions.bash"
	trap - EXIT
	exit 1
fi

function showHelp() {
	#
	# Display commandline help on STDOUT.
	#
	cat <<EOH
===============================================================================================================
	Script to move samplesheets to another location, potentially on another server.

Usage:
	$(basename "${0}") OPTIONS
Options:
	-h	Show this help.
	-d	DAT_DIR
	-g	Group.
	-l	Log level.
		Must be one of TRACE, DEBUG, INFO (default), WARN, ERROR or FATAL.

Config and dependencies:
	This script needs 4 config files, which must be located in ${CFG_DIR}:
	1. <group>.cfg       for the group specified with -g
	2. <this_host>.cfg   for this server. E.g.: "${HOSTNAME_SHORT}.cfg"
	3. sharedConfig.cfg  for all groups and all servers.
	In addition the library sharedFunctions.bash is required and this one must be located in ${LIB_DIR}.
===============================================================================================================
EOH
	trap - EXIT
	exit 0
}

#
##
### Main.
##
#

#
# Get commandline arguments.
#
log4Bash 'DEBUG' "${LINENO}" "${FUNCNAME:-main}" '0' "Parsing commandline arguments ..."
declare group=''
while getopts ":g:l:d:h" opt
do
	case "${opt}" in
		h)
			showHelp
			;;
		g)
			group="${OPTARG}"
			;;
		d)
			dat_dir="${OPTARG}"
			;;
		l)
			l4b_log_level="${OPTARG^^}"
			l4b_log_level_prio="${l4b_log_levels["${l4b_log_level}"]}"
			;;
		\?)
			log4Bash 'FATAL' "${LINENO}" "${FUNCNAME[0]:-main}" '1' "Invalid option -${OPTARG}. Try $(basename "${0}") -h for help."
			;;
		:)
			log4Bash 'FATAL' "${LINENO}" "${FUNCNAME[0]:-main}" '1' "Option -${OPTARG} requires an argument. Try $(basename "${0}") -h for help."
			;;
		*)
			log4Bash 'FATAL' "${LINENO}" "${FUNCNAME[0]:-main}" '1' "Unhandled option. Try $(basename "${0}") -h for help."
			;;	esac
done

#
# Check commandline options.
#
if [[ -z "${group:-}" ]]
then
	log4Bash 'FATAL' "${LINENO}" "${FUNCNAME:-main}" '1' 'Must specify a group with -g.'
fi

#
# Source config files.
#
log4Bash 'DEBUG' "${LINENO}" "${FUNCNAME:-main}" '0' "Sourcing config files ..."
declare -a configFiles=(
	"${CFG_DIR}/${group}.cfg"
	"${CFG_DIR}/${HOSTNAME_SHORT}.cfg"
	"${CFG_DIR}/sharedConfig.cfg"
	#"${HOME}/molgenis.cfg" Pull data from a DS server is currently not monitored using a Track & Trace Molgenis.
)

for configFile in "${configFiles[@]}"
do
	if [[ -f "${configFile}" && -r "${configFile}" ]]
	then
		log4Bash 'DEBUG' "${LINENO}" "${FUNCNAME[0]:-main}" '0' "Sourcing config file ${configFile} ..."
		#
		# In some Bash versions the source command does not work properly with process substitution.
		# Therefore we source a first time with process substitution for proper error handling
		# and a second time without just to make sure we can use the content from the sourced files.
		#
		# Disable shellcheck code syntax checking for config files.
		# shellcheck source=/dev/null
		mixed_stdouterr=$(source "${configFile}" 2>&1) || log4Bash 'FATAL' "${LINENO}" "${FUNCNAME[0]:-main}" "${?}" "Cannot source ${configFile}."
		# shellcheck source=/dev/null
		source "${configFile}"  # May seem redundant, but is a mandatory workaround for some Bash versions.
	else
		log4Bash 'FATAL' "${LINENO}" "${FUNCNAME[0]:-main}" '1' "Config file ${configFile} missing or not accessible."
	fi
done

if [[ -z "${dat_dir:-}" ]]
then
	log4Bash 'TRACE' "${LINENO}" "${FUNCNAME:-main}" '0' "default (${DAT_ROOT_DIR})"
else
	# shellcheck disable=SC2153
	DAT_ROOT_DIR="/groups/${GROUP}/${dat_dir}/"
	log4Bash 'TRACE' "${LINENO}" "${FUNCNAME:-main}" '0' "DAT_ROOT_DIR is set to ${DAT_ROOT_DIR}"
	if test -e "/groups/${GROUP}/${dat_dir}/"
	then
		log4Bash 'TRACE' "${LINENO}" "${FUNCNAME:-main}" '0' "${DAT_ROOT_DIR} is available"
		
	else
		log4Bash 'FATAL' "${LINENO}" "${FUNCNAME:-main}" '1' "${DAT_ROOT_DIR} does not exist, exit!"
	fi
fi

#
# Make sure only one copy of this script runs simultaneously
# per data collection we want to copy to prm -> one copy per group.
# Therefore locking must be done after
# * sourcing the file containing the lock function,
# * sourcing config files,
# * and parsing commandline arguments,
# but before doing the actual data transfers.
#
lockFile="${DAT_ROOT_DIR}/logs/${SCRIPT_NAME}.lock"
thereShallBeOnlyOne "${lockFile}"
log4Bash 'DEBUG' "${LINENO}" "${FUNCNAME:-main}" '0' "Successfully got exclusive access to lock file ${lockFile} ..."
log4Bash 'DEBUG' "${LINENO}" "${FUNCNAME:-main}" '0' "Log files will be written to ${DAT_ROOT_DIR}/logs ..."

#
# Define timestamp per day for a log file per day.
#
# We move all data in one go and not per batch/experiment/sample/project,
# so we cannot create a log file per batch/experiment/sample/project to signal *.finished or *.failed.
# Using a single log file for this script, would mean we would only get an email notification for *.failed once,
# which would not get cleaned up / reset during the next attempt to rsync data.
#

samplesheetsFolder="${DAT_ROOT_DIR}/samplesheets/"

#
# Find samplesheets.
#
readarray -t samplesheetsChecked < <(find "${samplesheetsFolder}" -maxdepth 1 -mindepth 1 -type f -name "*.${SAMPLESHEET_EXT}")
if [[ "${#samplesheetsChecked[@]}" -eq '0' ]]
then
	log4Bash 'TRACE' "${LINENO}" "${FUNCNAME[0]:-main}" '0' "No samplesheets found in ${samplesheetsFolder}."
	trap - EXIT
	exit 0
fi

for samplesheetChecked in "${samplesheetsChecked[@]}"
do

	sampleSheetName=$(basename "${samplesheetChecked%.*}")
	logDir="${DAT_ROOT_DIR}/logs/${sampleSheetName}/"
	# shellcheck disable=SC2174
	mkdir -m 2770 -p "${logDir}"
	export JOB_CONTROLE_FILE_BASE="${logDir}/${sampleSheetName}.${SCRIPT_NAME}"
	
	if [[ -e "${JOB_CONTROLE_FILE_BASE}.finished" ]] 
	then
		log4Bash 'TRACE' "${LINENO}" "${FUNCNAME:-main}" '0' "Skipping already processed batch ${samplesheet}."
		continue
	fi
	
	printf '' > "${JOB_CONTROLE_FILE_BASE}.started"
	
	declare -a lfs_dirs=()
	lfs_dirs=("${TMP_LFS}")
	
	if [[ "${GROUP}" == "umcg-labgnkbh" ]]
	then
		firstStepOfPipeline="DRAGEN"
		log4Bash 'TRACE' "${LINENO}" "${FUNCNAME:-main}" '0' "The samplesheet is a labgnkbh samplesheet"
	elif [[ "${samplesheetChecked}" =~ ^[0-9]+_[a-zA-Z0-9]+_[0-9]{4}_[a-zA-Z0-9]+\.csv$ ]]
	then
		log4Bash 'TRACE' "${LINENO}" "${FUNCNAME:-main}" '0' "The samplesheet is an inhouse samplesheet" 
		firstStepOfPipeline="DRAGEN"
	elif [[ "${samplesheetChecked}" == "GS_"* ]]
	then
		log4Bash 'TRACE' "${LINENO}" "${FUNCNAME:-main}" '0' "The samplesheet is GS samplesheet"
		firstStepOfPipeline=''
		if [[ "${samplesheetChecked}" == *"-RNA_"* ]]
		then
			log4Bash 'TRACE' "${LINENO}" "${FUNCNAME:-main}" '0' "The samplesheet is an RNA samplesheet, will push samplesheet to ${TMP_LFS} and ${SCR_LFS}"
			lfs_dirs=("${TMP_LFS}" "${SCR_LFS}")
		fi
	else
		log4Bash 'TRACE' "${LINENO}" "${FUNCNAME:-main}" '0' "The samplesheet is an inhouse project samplesheet"
		firstStepOfPipeline="POST_DRAGEN"
	fi

	for lfs_dir in "${lfs_dirs[@]}"
	do
		tries=1
		connected='false'
		while [[ "${tries}" -le 3 ]]
		do 
			if ssh -q -o BatchMode=yes -o ConnectTimeout=10 "${HOSTNAME_TMP}" exit 0
			then
				samplesheetDestination="${HOSTNAME_TMP}:/groups/${GROUP}/${lfs_dir}/Samplesheets/${firstStepOfPipeline}/"
				connected=true
				#
				# Move samplesheets with rsync
				#
				log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "Pushing samplesheet ${samplesheetChecked} using rsync to ${samplesheetDestination} ..."
				log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "See ${logDir}/rsync.log for details ..."

				/usr/bin/rsync -vt \
				--log-file="${logDir}/rsync.log" \
				"${samplesheetChecked}" \
				"${samplesheetDestination}" \
				>> "${JOB_CONTROLE_FILE_BASE}.started" || {
					log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "Rsyncing the samplesheet to ${samplesheetDestination} is not working"
					exit 1
					}
				break
			else
				log4Bash 'TRACE' "${LINENO}" "${FUNCNAME:-main}" '0' "Connection to ${HOSTNAME_TMP} is not working; try ${tries} out of 3"
				sleep 10
			fi
			tries=$((tries+1))
		done
		if [[ "${connected}" == 'false'	]]
		then
			log4Bash 'ERROR' "${LINENO}" "${FUNCNAME:-main}" '1' "Failed to connect to ${HOSTNAME_TMP} after 3 attempts"
			exit 1
		fi
	done
	rm -fv "${samplesheetChecked}"
	mv -v "${JOB_CONTROLE_FILE_BASE}."{started,finished}
done

#
# Clean exit.
#
log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "Finished."
trap - EXIT
exit 0
