#!/bin/bash

set -x
set -e

retry_command0() {
    local cmd="$@"
    local -i attempt=0
    local -i max_attempts=5
    local -i sleep_time=1  # Initial backoff delay in seconds

    until $cmd; do
        attempt+=1
        if (( attempt > max_attempts )); then
            echo "The command has failed after $max_attempts attempts."
            return 1
        fi
        echo "The command has failed. Retrying in $sleep_time seconds..."
        sleep $sleep_time
        sleep_time=$((sleep_time * 2))  # Double the backoff delay each time
    done
}

# A package repo may carry prep.sh to adjust the upstream source before it
# is packaged -- applying a patch, for instance.  It runs inside the source
# tree.  If it fails, the build fails: publishing the unadjusted source
# would ship a package its repo says it is not.
run_prep() {
    if [ -f /github/workspace/prep.sh ]; then
        if [ -x /github/workspace/prep.sh ]; then
            /github/workspace/prep.sh
        else
            sh /github/workspace/prep.sh
        fi
    fi
}

git config --global http.version HTTP/1.1
git config --global http.postBuffer 157286400

# The asset name carries the version, so the download URL has to come from the
# API.  Unauthenticated calls are rate limited at 60/hour per IP and runners
# share addresses, so this is a normal thing to lose a race to -- and losing it
# used to end the run right here with "DEB_URL=" and no other explanation:
# grep matched nothing, set -e saw the pipeline fail, and the script was gone
# before it could say why.  Use the token when the caller passed one, retry
# when we are refused, and if it still cannot be read, say which step failed.
github_api() {
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        curl -sS -H "Authorization: Bearer ${GITHUB_TOKEN}" \
             -H "Accept: application/vnd.github+json" "$1"
    else
        curl -sS -H "Accept: application/vnd.github+json" "$1"
    fi
}

latest_ocicl_deb_url() {
    github_api https://api.github.com/repos/ocicl/ocicl/releases/latest \
      | grep -o '"browser_download_url": *"[^"]*_amd64\.deb"' \
      | grep -o 'https://[^"]*'
}

DEB_URL=""
for attempt in 1 2 3 4 5; do
    DEB_URL=$(latest_ocicl_deb_url || true)
    if [ -n "$DEB_URL" ]; then
        break
    fi
    echo "Could not read the latest ocicl release (attempt ${attempt} of 5);" \
         "retrying in $((attempt * 5))s" >&2
    sleep $((attempt * 5))
done

if [ -z "$DEB_URL" ]; then
    echo "Giving up: found no _amd64.deb in the latest ocicl release." >&2
    echo "Either the release has no such asset, or the GitHub API refused us" >&2
    echo "-- an unauthenticated runner gets 60 calls an hour, and GITHUB_TOKEN" >&2
    echo "is ${GITHUB_TOKEN:+set}${GITHUB_TOKEN:-unset} here." >&2
    exit 1
fi

retry_command0 curl -LO "$DEB_URL"
dpkg -i ocicl_*_amd64.deb
ocicl setup > ~/.sbclrc
echo "(setf ocicl-runtime:*verbose* t)" >> ~/.sbclrc
echo "(setf ocicl-runtime:*download* t)" >> ~/.sbclrc
~/bin/sbcl --non-interactive --eval "(quit)"

ocicl version

cd /github/workspace

ls -l

grep "| source" README.org;
if [ $? -eq 0 ]; then
    NAME=$(head -1 README.org | cut -d\  -f2) ;
    PROTOCOL=$(grep "| source" README.org | awk '{ print $4 }' | cut -d: -f1) ;
    URI=$(grep "| source" README.org | awk '{ print $4 }' | cut -d: -f2-) ;
    SYSTEMS=$(grep "| systems" README.org | cut -f3 -d \|) ;
    mkdir src
    cd src
    case ${PROTOCOL} in
        git) retry_command0 git clone ${URI} ;
             VERSION=$(date +%Y%m%d)-$(grep "| commit" ../README.org | awk '{ print $4 }') ;
	           COMMIT=$(grep "| commit" ../README.org | awk '{ print $4 }' );
             SRCDIR=$(ls) ;
             mv ${SRCDIR} ${NAME}-${VERSION} ;
             SRCDIR=$(ls) ;
             cd ${SRCDIR} ;
             git submodule update --init --recursive ;
             echo ${VERSION} > _00_OCICL_VERSION
             echo ${NAME} > _00_OCICL_NAME
             git reset --hard ${COMMIT} ;
             rm -rf .git* ;
             run_prep ;
             cd .. ;
             tar cvfz ${NAME}-${VERSION}.tar.gz ${SRCDIR} ;
             ;;
        git-lfs) retry_command0 git clone ${URI} ;
             VERSION=$(date +%Y%m%d)-$(grep "| commit" ../README.org | awk '{ print $4 }') ;
	           COMMIT=$(grep "| commit" ../README.org | awk '{ print $4 }' );
             SRCDIR=$(ls) ;
             mv ${SRCDIR} ${NAME}-${VERSION} ;
             SRCDIR=$(ls) ;
             cd ${SRCDIR} ;
             retry_command0 git submodule update --init --recursive ;
             echo ${VERSION} > _00_OCICL_VERSION
             echo ${NAME} > _00_OCICL_NAME
             git reset --hard ${COMMIT} ;
             git lfs install ;
             retry_command0 git lfs fetch ;
             retry_command0 git lfs checkout ;
             rm -rf .git* ;
             run_prep ;
             cd .. ;
             tar cvfz ${NAME}-${VERSION}.tar.gz ${SRCDIR} ;
             ;;
        file) VERSION=$(grep "| version" ../README.org | awk '{ print $4 }') ;
              curl -L -o source.tar.gz ${URI} ;
              tar xvf source.tar.gz
              rm source.tar.gz
              SRCDIR=$(ls) ;
              mv ${SRCDIR} tmpname
              mv tmpname ${NAME}-${VERSION} ;
              cd ${SRCDIR}
              echo ${VERSION} > _00_OCICL_VERSION
              echo ${NAME} > _00_OCICL_NAME
              run_prep ;
              cd .. ;
              tar cvfz ${NAME}-${VERSION}.tar.gz ${SRCDIR} ;
              ;;
        *) echo Unrecognized PROTOCOL ${PROTOCOL} ;
           exit 1 ;
           ;;
    esac ;
    echo "(asdf:initialize-source-registry '(:source-registry :ignore-inherited-configuration (:tree #p\"$(cd ${SRCDIR}; pwd)/\")))" >> ~/.sbclrc ;
    echo ==== .sbclrc ===================================================================
    cat ~/.sbclrc
    # Build each system
    for S in ${SYSTEMS}; do
        echo ================================================================================
        echo Building ${S}
        echo ================================================================================ ;
        ~/bin/sbcl --dynamic-space-size 5120 --non-interactive --eval "(progn (asdf:load-system \"${S}\") (quit))";
    done;
    pwd
    echo ${NAME} > /github/workspace/NAME
    echo ${SYSTEMS} > /github/workspace/SYSTEMS
    echo ${VERSION} > /github/workspace/VERSION
fi
