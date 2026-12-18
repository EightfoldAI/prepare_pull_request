#!/bin/bash
# Varun Chopra <vchopra@eightfold.ai>
#
# This action runs every time a PR is updated & prepares it for CI.
# CI checks pull requests that are labeled 'needs_ci' and runs unit tests and lint.
# - If the 'needs_ci' label is present, no additional labels are added.
# - If the 'shipit' label is present, it ensures the 'needs_ci' label is added.
# - If neither 'needs_ci' nor 'shipit' are present, it adds the 'needs_ci:lite' label.
# - If 'ci_verified' label is present, it removes 'ci_verified' and adds 'needs_ci'.
# - If 'ci_verified:lite' label is present, it removes 'ci_verified:lite' and adds 'needs_ci:lite'.
# - Every needs_ci / needs_ci:lite it adds gets a needs_ci_dev / needs_ci_dev:lite beside it,
#   so the same PR runs in the dev region too (ENG-232724).

set -e

if [[ -z "$GITHUB_TOKEN" ]]; then
  echo "Set the GITHUB_TOKEN env variable."
  exit 1
fi

if [[ -z "$GITHUB_REPOSITORY" ]]; then
  echo "Set the GITHUB_REPOSITORY env variable."
  exit 1
fi

if [[ -z "$GITHUB_EVENT_PATH" ]]; then
  echo "Set the GITHUB_EVENT_PATH env variable."
  exit 1
fi

URI="https://api.github.com"
API_HEADER="Accept: application/vnd.github.v3+json"
AUTH_HEADER="Authorization: token ${GITHUB_TOKEN}"

# --- CI k8s --------------------------------------------------------------------------
# When the repository variable CI_K8S_TRIGGER (passed in by the calling workflow) is
# "true", every needs_ci / needs_ci:lite this action adds also starts the matching CI k8s
# workflow. A label added with GITHUB_TOKEN starts no workflow, so it is started with
# workflow_dispatch, which GITHUB_TOKEN may trigger (needs `actions: write`). Never fails
# the action.
ci_k8s_request() {  # ci_k8s_request <workflow file> [ef_region]: start a CI k8s run of this PR
  [[ "${CI_K8S_TRIGGER:-false}" == "true" ]] || return 0
  local ref inputs
  ref=$(jq -r '.repository.default_branch // "master"' "$GITHUB_EVENT_PATH")
  # ef_region: dev-us runs in the dev region (the workflow's dev job); none: us-west-2.
  inputs="\"pr\":\"${number}\"${2:+,\"ef_region\":\"$2\"}"
  curl -sSL -o /dev/null -w "dispatch $1 ${2:-us-west-2}: HTTP %{http_code}\n" \
    -H "${AUTH_HEADER}" -H "${API_HEADER}" -X POST -H "Content-Type: application/json" \
    -d "{\"ref\":\"${ref}\",\"inputs\":{${inputs}}}" \
    "${URI}/repos/${GITHUB_REPOSITORY}/actions/workflows/${1}/dispatches" || true
}

# Every needs_ci / needs_ci:lite this action adds asks for the dev region's run too
# (ENG-232724): its own label, its own dispatch, and its own run that removes the label.
mirror_to_dev() {  # mirror_to_dev <full|lite>: ask for this PR's dev-us run of that mode
  local dev_label workflow existing
  if [[ "$1" == "lite" ]]; then
    dev_label="needs_ci_dev:lite"
    workflow="ci_k8s_lite.yml"
  else
    dev_label="needs_ci_dev"
    workflow="ci_k8s_full.yml"
  fi
  for existing in $labels; do
    if [[ "$existing" == "$dev_label" ]]; then
      echo "$dev_label is already present"
      return 0
    fi
  done
  add_label "$dev_label"
  ci_k8s_request "$workflow" dev-us
}
# --------------------------------------------------------------------------------------

action=$(jq --raw-output .action "$GITHUB_EVENT_PATH")
pr_body=$(jq --raw-output .pull_request.body "$GITHUB_EVENT_PATH")
number=$(jq --raw-output .pull_request.number "$GITHUB_EVENT_PATH")
title=$(jq --raw-output .pull_request.title "$GITHUB_EVENT_PATH")
draft=$(jq --raw-output .pull_request.draft "$GITHUB_EVENT_PATH")

echo $title
echo $draft

if [[ "$draft" == "true" ]]; then
  echo "Skipping PR since it's still in draft."
  exit 0
fi

add_comment(){
  curl -sSL \
    -H "${AUTH_HEADER}" \
    -H "${API_HEADER}" \
    -X POST \
    -H "Content-Type: application/json" \
    -d "{\"body\":\"${1}\"}" \
    "${URI}/repos/${GITHUB_REPOSITORY}/issues/${number}/comments"
}

add_label(){
  curl -sSL \
    -H "${AUTH_HEADER}" \
    -H "${API_HEADER}" \
    -X POST \
    -H "Content-Type: application/json" \
    -d "{\"labels\":[\"${1}\"]}" \
    "${URI}/repos/${GITHUB_REPOSITORY}/issues/${number}/labels"
}

remove_label(){
  curl -sSL \
    -H "${AUTH_HEADER}" \
    -H "${API_HEADER}" \
    -X DELETE \
    "${URI}/repos/${GITHUB_REPOSITORY}/issues/${number}/labels/${1// /%20}"
}

body=$(curl -sSL -H "${AUTH_HEADER}" -H "${API_HEADER}" "${URI}/repos/${GITHUB_REPOSITORY}/pulls/${number}")

labels=$(echo "$body" | jq --raw-output '.labels[].name')

IFS=$'\n'

alternate_python_version=":3.13"
current_python_version=":3.13"
needs_ci_label_present=false
needs_ci_lite_label_present=false
shipit_label_present=false
alt_needs_ci_label_present=false

for label in $labels; do
  case $label in
    ci_verified)
      echo "Removing label: $label and adding needs_ci"
      remove_label "$label"
      add_label "needs_ci"
      ci_k8s_request "ci_k8s_full.yml"
      mirror_to_dev full
      needs_ci_label_present=true
      ;;
    ci_verified:lite)
      echo "Removing label: $label and adding needs_ci:lite"
      remove_label "$label"
      add_label "needs_ci:lite"
      ci_k8s_request "ci_k8s_lite.yml"
      mirror_to_dev lite
      needs_ci_lite_label_present=true
      ;;
    # "ci_verified${alternate_python_version}")
    #   echo "Removing label: $label and adding needs_ci${alternate_python_version}"
    #   remove_label "$label"
    #   add_label "needs_ci${alternate_python_version}"
    #   alt_needs_ci_label_present=true
    #   ;;
    # "ci_verified${alternate_python_version}:lite")
    #   echo "Removing label: $label"
    #   remove_label "$label"
    #   ;;
    needs_ci)
      echo "needs_ci label is already present"
      needs_ci_label_present=true
      ;;
    needs_ci:lite)
      echo "needs_ci:lite label is already present"
      needs_ci_lite_label_present=true
      ;;
    needs_ci_dev|needs_ci_dev:lite)
      echo "$label is already present"
      ;;
    # "needs_ci${alternate_python_version}")
    #   echo "needs_ci${alternate_python_version} label is already present"
    #   alt_needs_ci_label_present=true
    #   ;;
    shipit)
      echo "shipit label is present"
      shipit_label_present=true
      ;;
    *)
      echo "Unknown label $label"
      ;;
  esac
done

if [[ "$shipit_label_present" = true ]]; then
  if [[ "$needs_ci_label_present" = false ]]; then
    add_label "needs_ci"
    ci_k8s_request "ci_k8s_full.yml"
    mirror_to_dev full
  fi
  if [[ "$alt_needs_ci_label_present" = false && "$current_python_version" != "$alternate_python_version" ]]; then
    add_label "needs_ci${alternate_python_version}"
  fi
else
  if [[ "$needs_ci_lite_label_present" = false && "$needs_ci_label_present" = false ]]; then
    add_label "needs_ci:lite"
    ci_k8s_request "ci_k8s_lite.yml"
    mirror_to_dev lite
  fi
fi

echo "Pull request passed all checkpoints!"

