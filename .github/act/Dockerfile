# Runner image for running .github/workflows/moodle-ci.yml locally with act
# (https://github.com/nektos/act). It adds what GitHub's hosted ubuntu-24.04
# runner ships but act's image lacks: locale-gen, mysql/psql clients, nvm.
#
#   docker build -t local/act-ubuntu:24.04-moodle .github/act
#   act push -W .github/workflows/moodle-ci.yml \
#       -P ubuntu-24.04=local/act-ubuntu:24.04-moodle --pull=false
FROM catthehacker/ubuntu:act-24.04
RUN apt-get update -q \
 && DEBIAN_FRONTEND=noninteractive apt-get install -yq locales mysql-client postgresql-client \
 && rm -rf /var/lib/apt/lists/*
RUN git clone -q --depth 1 --branch v0.40.3 https://github.com/nvm-sh/nvm.git /root/.nvm
