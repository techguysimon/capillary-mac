#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
PATH=$HOME/.blood/bin:$PATH
export PATH
sh checks/pollution.sh "$@"
blood check --all-errors
blood lint
blood test
