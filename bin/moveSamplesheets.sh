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
	Script to check samplesheets and move them to another location, potentially on another server.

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
sampleType='DNA'
#
# Find samplesheets.
#

readarray -t samplesheetsChecked < <(find "${samplesheetsFolder}" -maxdepth 1 -mindepth 1 -type f -name "*.${SAMPLESHEET_EXT}")
if [[ "${#samplesheetsChecked[@]}" -eq '0' ]]
then
	log4Bash 'INFO' "${LINENO}" "${FUNCNAME[0]:-main}" '0' "No samplesheets found in ${samplesheetsFolder}."
	trap - EXIT
	exit 0
fi

for samplesheetChecked in "${samplesheetsChecked[@]}"
do
	# if samplesheets[@] is empty this means that the samplesheet is coming from a different machine, so we need logDir and${JOB_CONTROLE_FILE_BASE}.started file
	sampleSheetName=$(basename "${samplesheetChecked%.*}")
	logDir="${DAT_ROOT_DIR}/logs/${sampleSheetName}/"
	# shellcheck disable=SC2174
	mkdir -m 2770 -p "${logDir}"
	export JOB_CONTROLE_FILE_BASE="${logDir}/${sampleSheetName}.${SCRIPT_NAME}"
	
	declare -a _sampleSheetColumnNames=()
	declare -A _sampleSheetColumnOffsets=()

	IFS="${SAMPLESHEET_SEP}" read -r -a _sampleSheetColumnNames <<< "$(head -1 "${samplesheetChecked}")"
	
	for (( _offset = 0 ; _offset < ${#_sampleSheetColumnNames[@]} ; _offset++ ))
	do
		_sampleSheetColumnOffsets["${_sampleSheetColumnNames[${_offset}]}"]="${_offset}"
	done

	firstStepOfPipeline="${REPLACEDPIPELINECOLUMN%%+*}"
	projectSamplesheet='false'
	if [[ -n "${_sampleSheetColumnOffsets["SentrixBarcode_A"]+isset}" ]] 
	then
		log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "This is a GAP samplesheet. There is no samplesheetCheck at this moment."
		projectSamplesheet="false"
	elif [[ "${samplesheetChecked}" == *"GS_"* ]]
	then
		log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "${samplesheetChecked} > This is a GS samplesheet. No samplesheetCheck (yet).. A lot of required columns for in house are not required for GS"
		projectSamplesheet="true"
	elif [[ "${group}" == "patho" ]]
	then
		log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "This is a Patho samplesheet. There is no need for samplesheetCheck."
		projectSamplesheet="false"
	else
	# We want to check whether the samplesheet is a project samplesheet or a rawdata samplesheet
		if checkSampleSheet.py --input "${samplesheetChecked}" --log "${samplesheetChecked}.log"
		then
			log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "Checking if samplesheet is project samplesheet"
			check=$(cat "${samplesheetChecked}.log")
			if [[ "${check}" == *'projectSamplesheet'* ]]
			then
				projectSamplesheet="true"
			fi
		fi
	fi

	if [[ -n "${_sampleSheetColumnOffsets["build"]+isset}" ]] 
	then
		log4Bash 'TRACE' "${LINENO}" "${FUNCNAME:-main}" '0' "Build column present"
	else
		log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "Build column is missing in the header, will add a build column with 'GRCh37' values."
		awk '{if (NR ==1){print $0",build"}else{print $0",GRCh37"}}' "${samplesheetChecked}" > "${samplesheetChecked}.build"
		mv "${samplesheetChecked}.build" "${samplesheetChecked}"
	fi
	#
	# When samplesheet is GENOMESCAN the samplesheet has to go to the Samplesheets root folder (no bucket)
	#
	pipelineRNA='false'
	if [[ "${projectSamplesheet}" == "true" ]]
	then
		if [[ "${REPLACEDPIPELINECOLUMN}" == *"DRAGEN"* ]]
		then
			firstStepOfPipeline=''
			log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "The samplesheet is a DRAGEN project samplesheet, the first step of the pipeline will be set to an empty string (samplesheet will be put in correct bucket in a later stage of the pipeline)."
			_sampleTypeFieldIndex=$((${_sampleSheetColumnOffsets['sampleType']} + 1))
			## In future this valueInSamplesheet will be replaced by DARWIN to the real value.
			readarray -t valueInSamplesheetSampleType < <(tail -n +2 "${samplesheetChecked}" | cut -d "${SAMPLESHEET_SEP}" -f "${_sampleTypeFieldIndex}" | sort | uniq )
			if [[ "${valueInSamplesheetSampleType[0]}" == "RNA" ]]
			then
				pipelineRNA='true'
			fi
		else
			if [[ -n "${_sampleSheetColumnOffsets['sampleType']+isset}" ]] 
			then
				_sampleTypeFieldIndex=$((${_sampleSheetColumnOffsets['sampleType']} + 1))
				## In future this valueInSamplesheet will be replaced by DARWIN to the real value.
				readarray -t valueInSamplesheetSampleType < <(tail -n +2 "${samplesheetChecked}" | cut -d "${SAMPLESHEET_SEP}" -f "${_sampleTypeFieldIndex}" | sort | uniq )
				if [[ "${valueInSamplesheetSampleType[0]}" == "RNA" ]]
				then
					sampleType="${valueInSamplesheetSampleType[0]}"
					REPLACEDPIPELINECOLUMN="${REPLACEDPIPELINECOLUMN}_${sampleType}"
					firstStepOfPipeline="NGS_${sampleType}"
					
				else
					sampleType="${valueInSamplesheetSampleType[0]}"
					firstStepOfPipeline="POST_DRAGEN"
				fi
			else
				firstStepOfPipeline="POST_DRAGEN"
			fi
				log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "The samplesheet is a project samplesheet (no demultiplexing); firstStepOfPipeline was set to ${firstStepOfPipeline}."
		fi
	fi
	declare -a lfs_dirs=()
	if [[ "${pipelineRNA}" == "true" ]]
	then
		log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "This is RNA data, will push samplesheet to ${TMP_LFS} and ${SCR_LFS}"
		lfs_dirs=("${TMP_LFS}" "${SCR_LFS}")

	else
		log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "push samplesheet to ${TMP_LFS}"
		lfs_dirs=("${TMP_LFS}")
	fi

	for lfs_dir in "${lfs_dirs[@]}"
	do
		# shellcheck disable=SC2153
		samplesheetDestination="${HOSTNAME_TMP}:/groups/${GROUP}/${lfs_dir}/Samplesheets/${firstStepOfPipeline}/"
		#
		# Move samplesheets with rsync
		#
		log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "Pushing samplesheet ${samplesheetChecked} using rsync to ${samplesheetDestination} ..."
		log4Bash 'INFO' "${LINENO}" "${FUNCNAME:-main}" '0' "See ${logDir}/rsync.log for details ..."

			/usr/bin/rsync -vt \
			--log-file="${logDir}/rsync.log" \
			"${samplesheetChecked}" \
			"${samplesheetDestination}" \
			>> "${JOB_CONTROLE_FILE_BASE}.started" || exit 1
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
