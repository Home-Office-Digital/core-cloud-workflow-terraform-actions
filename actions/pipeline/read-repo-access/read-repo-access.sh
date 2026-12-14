#!/usr/bin/env bash
# Point git at one read-only deploy key per private repository, for the rest of the job.
# Env: READ_REPO_ACCESS_KEYS (OpenSSH private keys, one per repository).
# Writes: GIT_CONFIG_*, GIT_SSH_COMMAND (GITHUB_ENV), and key files under RUNNER_TEMP.
set -euo pipefail
umask 077

if [ -z "${READ_REPO_ACCESS_KEYS}" ]; then
  echo "No read_repo_access_keys passed, skipping."
  exit 0
fi

dir="${RUNNER_TEMP}/read-repo-access"
rm -rf "${dir}"
mkdir "${dir}"

curl -fsSL --retry 3 https://api.github.com/meta \
  | jq -er '.ssh_keys[] | "github.com " + .' > "${dir}/known_hosts"

tr -d '\r' <<< "${READ_REPO_ACCESS_KEYS}" | awk -v dir="${dir}" '
  /^-----BEGIN OPENSSH PRIVATE KEY-----$/ { n++; file = sprintf("%s/key_%d", dir, n) }
  file != "" { print > file }
  /^-----END OPENSSH PRIVATE KEY-----$/ { close(file); file = "" }
'

shopt -s nullglob
keys=("${dir}"/key_*)
if [ "${#keys[@]}" -eq 0 ]; then
  echo "::error::read_repo_access_keys holds no OpenSSH private keys."
  exit 1
fi

count="${GIT_CONFIG_COUNT:-0}"
n=0
for key in "${keys[@]}"; do
  n=$((n + 1))
  comment="$(ssh-keygen -lf "${key}" | awk '{ $1 = ""; $2 = ""; $NF = ""; gsub(/^ +| +$/, ""); print }')"
  if [[ ! "${comment}" =~ ^git@github\.com:([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)\.git$ ]]; then
    echo "::error::Read repo access key ${n} has comment '${comment}', not git@github.com:<owner>/<repo>.git, so it can't be matched to a repository."
    exit 1
  fi
  repo_path="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
  host="read-repo-access-${n}"
  {
    echo "Host ${host}"
    echo "  HostName github.com"
    echo "  User git"
    echo "  IdentityFile \"${key}\""
    echo "  IdentitiesOnly yes"
    echo "  IdentityAgent none"
    echo "  BatchMode yes"
    echo "  HostKeyAlias github.com"
    echo "  UserKnownHostsFile \"${dir}/known_hosts\""
    echo "  StrictHostKeyChecking yes"
  } >> "${dir}/ssh_config"

  for url in "https://github.com/${repo_path}.git" \
             "git@github.com:${repo_path}.git" \
             "ssh://git@github.com/${repo_path}.git"; do
    {
      echo "GIT_CONFIG_KEY_${count}=url.ssh://${host}/${repo_path}.git.insteadOf"
      echo "GIT_CONFIG_VALUE_${count}=${url}"
    } >> "${GITHUB_ENV}"
    count=$((count + 1))
  done

  greeting="$(ssh -F "${dir}/ssh_config" -T "${host}" 2>&1 || true)"
  if [[ "${greeting}" == *"successfully authenticated"* ]]; then
    echo "Loaded read-only deploy key for ${repo_path}"
  else
    echo "::error::GitHub rejected the read repo access key for ${repo_path}. Check the deploy key still exists on that repository."
    exit 1
  fi
done

{
  echo "GIT_CONFIG_COUNT=${count}"
  echo "GIT_SSH_COMMAND=ssh -F \"${dir}/ssh_config\""
} >> "${GITHUB_ENV}"
