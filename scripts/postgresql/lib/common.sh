#!/usr/bin/env bash
# Library of apply_declared.sh: the constants that it and the functions of this folder share. They are defined once,
# because a readonly variable cannot be defined again in the subshell of a function.

# "<name>_role_owner" has to fit into the 63 bytes of a PostgreSQL identifier
# shellcheck disable=SC2034 # used by apply_declared.sh and the other files of this folder
readonly MAX_NAME_LENGTH=52
# A schema name is not part of a role name, so it may use the whole 63 bytes
# shellcheck disable=SC2034
readonly MAX_SCHEMA_NAME_LENGTH=63
# PostgreSQL cuts longer role names to 63 bytes without an error, so the full login name <db>_<user> is checked
# shellcheck disable=SC2034
readonly MAX_LOGIN_NAME_LENGTH=63
# The role comment that marks personal logins (person_grant, person_revoke, export_declared.sh use the same text)
# shellcheck disable=SC2034
readonly PERSON_MARKER="gitops: person login"
