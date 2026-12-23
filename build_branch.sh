#!/usr/bin/env bash
set -euo pipefail

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

# Task prefixes recognised in storage comments. Add new prefixes here.
task_id='(TASK|GT|PT)-[0-9]+'

rebuild_task=
if (( $# > 0 )); then
    if [[ $# == 2 && $1 == --rebuild && $2 =~ ^${task_id}$ ]]; then
        rebuild_task=$2
    else
        die 'Usage: bash build_branch.sh [--rebuild <TASK|GT|PT>-<number>]'
    fi
fi

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
configuration_merge="$script_dir/merge-configuration-child-objects.awk"
[[ -r $configuration_merge ]] ||
    die "Place merge-configuration-child-objects.awk next to $0."
root=$(git rev-parse --show-toplevel)
cd -- "$root"

remote=origin
configuration=src/cf/Configuration.xml
generated_files=(src/cf/VERSION src/cf/dumplist.txt)
git fetch --prune --no-tags "$remote" "+refs/heads/*:refs/remotes/$remote/*"

ref_tip() {
    local oid
    if oid=$(git rev-parse --verify --quiet "$1"); then
        printf '%s\n' "$oid"
    else
        [[ $? == 1 ]] || return 1
    fi
}

branch_tip() {
    local branch=$1 local_tip remote_tip
    local_tip=$(ref_tip "refs/heads/$branch")
    remote_tip=$(ref_tip "refs/remotes/$remote/$branch")
    if [[ -z $local_tip || $local_tip == "$remote_tip" ]]; then
        printf '%s\n' "$remote_tip"
    elif [[ -z $remote_tip ]] || git merge-base --is-ancestor "$remote_tip" "$local_tip"; then
        printf '%s\n' "$local_tip"
    elif git merge-base --is-ancestor "$local_tip" "$remote_tip"; then
        printf '%s\n' "$remote_tip"
    else
        die "Local and remote $branch have diverged. Reconcile them before building."
    fi
}

main=$(branch_tip main)
storage=$(branch_tip storage_1c)
[[ -n $main && -n $storage ]] || die 'Branches main and storage_1c are required.'

checkpoint=
if [[ -z $rebuild_task ]]; then
    checkpoint_local=$(ref_tip refs/heads/branch_sync_hran)
    checkpoint_remote=$(ref_tip "refs/remotes/$remote/branch_sync_hran")
    checkpoint=$(branch_tip branch_sync_hran)
fi
checkpoint=${checkpoint:-$main}
source_commits=$(git log --topo-order --reverse --no-merges --format='%H %s' "$checkpoint..$storage")

declare -A task_commits=()
tasks=()
task_pattern="(^|[^[:alnum:]_-])(${task_id})(\$|[^[:alnum:]_-])"
while read -r commit subject; do
    [[ $subject =~ $task_pattern ]] || continue
    task=${BASH_REMATCH[2]}
    [[ -z $rebuild_task || $task == "$rebuild_task" ]] || continue
    if [[ -z ${task_commits[$task]:-} ]]; then
        tasks+=("$task")
    fi
    task_commits[$task]+="$commit "
done <<< "$source_commits"

if (( ${#tasks[@]} == 0 )); then
    [[ -z $rebuild_task ]] ||     die "No commits for $rebuild_task in main..storage_1c."
    printf 'No new task commits in storage_1c.\n'
    exit 0
fi

scratch=$(mktemp -d)
worktree="$scratch/worktree"
cleanup() {
    local status=$?
    if [[ -d $worktree ]]; then
        git worktree remove --force "$worktree" || status=1
    fi
    rm -f -- "$scratch"/{base,current,incoming,children,merged}{,.masked}
    rmdir -- "$scratch" || status=1
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
git worktree add --quiet --detach "$worktree" "$main"

wt_git() {
    git -C "$worktree" "$@"
}

replace_children() {
    local file=$1 children=$2 line newline inside=false
    local opening='^[[:space:]]*<ChildObjects>[[:space:]]*$'
    local closing='^[[:space:]]*</ChildObjects>[[:space:]]*$'
    while :; do
        newline=$'\n'
        if ! IFS= read -r line; then
            [[ -n $line ]] || break
            newline=
        fi
        if [[ $line =~ $opening ]]; then
            printf '%s%s' "$line" "$newline" || return 1
            cat -- "$children" || return 1
            inside=true
        elif [[ $line =~ $closing ]]; then
            inside=false
            printf '%s%s' "$line" "$newline" || return 1
        elif [[ $inside == false ]]; then
            printf '%s%s' "$line" "$newline" || return 1
        fi
    done < "$file"
}

merge_configuration() {
    local stage file
    local files=(base current incoming)
    for stage in 1 2 3; do
        file="$scratch/${files[stage-1]}"
        wt_git show ":$stage:$configuration" > "$file" || return 1
        replace_children "$file" /dev/null > "$file.masked" || return 1
    done
    awk -f "$configuration_merge" \
        "$scratch/base" "$scratch/current" "$scratch/incoming" > "$scratch/children" || return 1
    git merge-file -p "$scratch/current.masked" "$scratch/base.masked" "$scratch/incoming.masked" \
        > "$scratch/merged" || return 1
    replace_children "$scratch/merged" "$scratch/children" > "$worktree/$configuration" || return 1
    wt_git add -- "$configuration"
}

missing_file_prerequisite() {
    local commit=$1 path=$2 parent_blob source_blob prerequisite paths history
    [[ -n $path && $path != *$'\n'* ]] || return 1
    parent_blob=$(wt_git rev-parse --verify --quiet ":1:$path") || return 1
    if wt_git cat-file -e ":2:$path" 2>/dev/null; then
        return 1
    fi
    wt_git cat-file -e ":3:$path" 2>/dev/null || return 1
    history=$(wt_git log -1 --format=%H HEAD -- "$path") || return 1
    [[ -z $history ]] || return 1

    prerequisite=$(wt_git log -1 --diff-filter=A --format=%H "$commit^" -- "$path") || return 1
    [[ -n $prerequisite ]] || return 1
    source_blob=$(wt_git rev-parse --verify --quiet "$prerequisite:$path") || return 1
    [[ $source_blob == "$parent_blob" ]] || return 1
    # Only import a prerequisite that supplies this exact file without unrelated edits.
    paths=$(wt_git -c core.quotePath=false diff-tree --no-commit-id --name-only -r "$prerequisite" \
        -- . ":(exclude)${generated_files[0]}" ":(exclude)${generated_files[1]}") || return 1
    [[ $paths == "$path" ]] || return 1
    printf '%s\n' "$prerequisite"
}

apply_task_commit() {
    local commit=$1 conflicts prerequisite
    printf 'Applying %s to %s\n' "$commit" "$task"
    if ! wt_git cherry-pick --no-commit "$commit"; then
        conflicts=$(wt_git diff --name-only --diff-filter=U)
        [[ -n $conflicts ]] || die "Cherry-pick failed for $commit."
    fi
    wt_git rm --force --ignore-unmatch -- "${generated_files[@]}"
    conflicts=$(wt_git -c core.quotePath=false diff --name-only --diff-filter=U)
    if [[ $conflicts == "$configuration" ]]; then
        merge_configuration || die "Could not safely merge $configuration for $commit."
    elif [[ -n $conflicts ]]; then
        prerequisite=$(missing_file_prerequisite "$commit" "$conflicts") ||
            die "Unresolved conflicts for $commit: $conflicts"
        printf 'Applying prerequisite %s for %s\n' "$prerequisite" "$commit"
        wt_git cherry-pick --quit
        wt_git reset --hard HEAD
        apply_task_commit "$prerequisite"
        apply_task_commit "$commit"
        return
    fi
    wt_git cherry-pick --quit
    if ! wt_git diff --cached --quiet; then
        wt_git commit -C "$commit"
    fi
}

updates=()
push_refs=()
leases=()
stage_branch() {
    local branch=$1 tip=$2 current=$3 remote_tip=$4 ref="refs/heads/$1" checked_out
    if [[ $current != "$tip" ]]; then
        checked_out=$(git for-each-ref --format='%(worktreepath)' "$ref")
        [[ -z $checked_out ]] || die "Switch away from $branch in $checked_out before building it."
        if [[ -n $current ]]; then
            updates+=("update $ref $tip $current")
        else
            updates+=("create $ref $tip")
        fi
    fi
    if [[ $remote_tip != "$tip" ]]; then
        push_refs+=("$tip:$ref")
        if [[ -n $rebuild_task ]]; then
            leases+=("--force-with-lease=$ref:$remote_tip")
        fi
    fi
}

for task in "${tasks[@]}"; do
    branch="feature/$task"
    local_tip=$(ref_tip "refs/heads/$branch")
    remote_tip=$(ref_tip "refs/remotes/$remote/$branch")
    base=$main
    if [[ -z $rebuild_task ]]; then
        existing=$(branch_tip "$branch")
        base=${existing:-$main}
    fi
    wt_git switch --quiet --detach "$base"
    read -r -a commits <<< "${task_commits[$task]}"
    for commit in "${commits[@]}"; do
        apply_task_commit "$commit"
    done
    tip=$(wt_git rev-parse HEAD)
    stage_branch "$branch" "$tip" "$local_tip" "$remote_tip"
done

if [[ -z $rebuild_task ]]; then
    wt_git switch --quiet --detach "$checkpoint"
    wt_git merge --no-ff --no-edit "$storage" -m 'Автоматический merge storage_1c'
    tip=$(wt_git rev-parse HEAD)
    stage_branch branch_sync_hran "$tip" "$checkpoint_local" "$checkpoint_remote"
fi

if (( ${#push_refs[@]} > 0 )); then
    git push --atomic --no-follow-tags "${leases[@]}" "$remote" "${push_refs[@]}"
fi
if (( ${#updates[@]} > 0 )); then
    printf '%s\n' "${updates[@]}" | git update-ref -m 'Build task branches from storage_1c' --stdin
fi
printf 'Processed tasks: %s\n' "${#tasks[@]}"
