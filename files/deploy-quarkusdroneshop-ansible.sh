#!/bin/bash
#set -e
# For development export the enviorment variable below
#export DEVELOPMENT=true 
export PS4='+(${BASH_SOURCE}:${LINENO}): ${FUNCNAME[0]:+${FUNCNAME[0]}(): }'
set -x

if [ "$EUID" -ne 0 ]
then 
  export USE_SUDO="sudo"
fi

# Print usage
function usage() {
  echo -n "${0} [OPTION]
 Options:
  -d      Add domain 
  -t      OpenShift Token
  -s      Store ID
  -h      Display this help and exit
  -u      Uninstall droneshop 
  To deploy qaurkusdroneshop-ansible playbooks
  ${0}  -d ocp4.example.com -t sha-123456789  -s ATLANTA
  To Delete qaurkusdroneshop-ansible playbooks from OpenShift
  ${0}  -d ocp4.example.com -t sha-123456789  -s ATLANTA -u true
"
}

# 一時ファイルの置き場所。サイトを並行して動かすときは、PLATFORM_TMP でサイトごとに分ける
TMPD="${PLATFORM_TMP:-/tmp}"

# ロールを入れる。このスクリプトがあるリポジトリ (tasks/ など) を、そのまま使う。
# GitHub から取り直すと、手元の修正が push するまで効かず、playbooks/ やシェルと版が混ざる。
# ROLE_SOURCE=git で、GitHub から取る (DEVELOPMENT=true は dev ブランチ)。手元にロールが無いときも、GitHub から取る
function install_role(){
  local src url="git+https://github.com/quarkusdroneshop/quarkusdroneshop-ansible.git" dest d
  src="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  if [ "${ROLE_SOURCE:-local}" = git ] || [ ! -f "$src/tasks/main.yml" ]; then
    [ "${DEVELOPMENT:-}" != true ] || url="$url,dev"
    echo "ロールを GitHub から取得します"
    ${USE_SUDO} ansible-galaxy install --force "$url"
    return
  fi
  dest="$(${USE_SUDO} sh -c 'echo "$HOME"')/.ansible/roles/quarkusdroneshop-ansible"
  echo "手元のロールを使います: $src"
  ${USE_SUDO} rm -rf "$dest" && ${USE_SUDO} mkdir -p "$dest" || return 1
  for d in defaults files handlers meta tasks templates vars; do
    [ ! -d "$src/$d" ] || ${USE_SUDO} cp -R "$src/$d" "$dest/" || return 1
  done
}

function configure-ansible-and-playbooks(){
  echo "Check if community.kubernetes exists"
  if [ ! -d ~/.ansible/collections/ansible_collections/community/kubernetes ] || [ ! -d /root/.ansible/collections/ansible_collections/community/kubernetes ];
  then 
    echo "Installing community.kubernetes ansible role"
    ${USE_SUDO} git clone https://github.com/ansible-collections/kubernetes.core.git
    ${USE_SUDO} mkdir -p /home/${USER}/.ansible/plugins/modules
    ${USE_SUDO} cp kubernetes.core/plugins/action/k8s.py /home/${USER}/.ansible/plugins/modules/
    ${USE_SUDO} ansible-galaxy collection install community.kubernetes
    ${USE_SUDO} ansible-galaxy collection install kubernetes.core
    ${USE_SUDO} ansible-galaxy collection install cloud.common
    ${USE_SUDO} ansible-galaxy collection install community.general
    ${USE_SUDO} pip3 install kubernetes || exit $?
    ${USE_SUDO} pip3 install openshift || exit $?
    ${USE_SUDO} pip3 install jmespath || exit $?
  fi 

  echo "Check if quarkusdroneshop-ansible role exists"
  if [ ! -z ${USE_SUDO} ];
  then 
    ROLE_LOC=$(${USE_SUDO}  find  /root/.ansible/roles -name quarkusdroneshop-ansible)
  else 
    ROLE_LOC=$(find  ~/.ansible/roles -name quarkusdroneshop-ansible)
  fi 
  

  ${USE_SUDO} rm -rf ${ROLE_LOC}
  install_role || exit $?
  if [[ $DEVELOPMENT == "true" ]]; then DEVMOD="-vv"; fi
  echo "****************"
  echo "Start Deployment"
  echo "****************"
  
  checkpipmodules
  echo "${USE_SUDO} ansible-playbook  ${TMPD}/deploy-quarkus-shop.yml -t $(cat ${TMPD}/tags) --extra-vars delete_deployment=${DESTROY} ${DEVMOD}"
  ${USE_SUDO} ansible-playbook  ${TMPD}/deploy-quarkus-shop.yml -t $(cat ${TMPD}/tags) --extra-vars delete_deployment=${DESTROY} ${DEVMOD} -e 'ansible_python_interpreter=/usr/bin/python3' ${DEBUG}
  local playbook_rc=$?
  if [ ${playbook_rc} -ne 0 ]; then
    echo "Ansible playbook failed (exit code ${playbook_rc}). Stopping." >&2
    exit ${playbook_rc}
  fi
}

function destory_drone_shop(){
  echo "******************"
  echo "Destroy Deployment"
  echo "******************"
  configure-ansible-and-playbooks
  checkpipmodules

  echo "${USE_SUDO} ansible-playbook  ${TMPD}/deploy-quarkus-shop.yml -t $(cat ${TMPD}/tags) --extra-vars delete_deployment=${DESTROY} ${DEVMOD}"
  ${USE_SUDO} ansible-playbook  ${TMPD}/deploy-quarkus-shop.yml -t $(cat ${TMPD}/tags) --extra-vars delete_deployment=${DESTROY} ${DEVMOD} -e 'ansible_python_interpreter=/usr/bin/python3'  ${DEBUG}
  local playbook_rc=$?
  if [ ${playbook_rc} -ne 0 ]; then
    echo "Ansible playbook failed (exit code ${playbook_rc}). Stopping." >&2
    exit ${playbook_rc}
  fi
}

function checkpipmodules(){
  if python3 -c "import openshift" &> /dev/null; then
    echo 'openshift pip module is installed '
  else
      echo 'openshift pip module is not installed '
      exit $?
  fi

  if python3 -c "import kubernetes" &> /dev/null; then
    echo 'kubernetes pip module is installed '
  else
      echo 'kubernetes pip module is not installed '
      exit $?
  fi

  if python3 -c "import jmespath" &> /dev/null; then
    echo 'jmespath pip module is installed '
  else
      echo 'jmespath pip module is not installed '
      exit $?
  fi
}

function run_tags(){
  if [ ! -f ${TMPD}/tags ];
  then 
    touch ${TMPD}/tags.temp
  fi 

  case $1 in
    AMQ_STREAMS) echo -n "amq " >> ${TMPD}/tags.temp ;;
    CONFIGURE_POSTGRES) echo -n "postgres " >> ${TMPD}/tags.temp ;;
  esac
}

if [ -z "$1" ];
then
  usage
  exit 1
fi

while getopts ":d:t:s:h:u:" arg; do
  case $arg in
    h) export  HELP=True;;
    d) export  DOMAIN=$OPTARG;;
    t) export  OCP_TOKEN=$OPTARG;;
    s) export  STORE_ID=$OPTARG;;
    u) export  DESTROY=$OPTARG;;
  esac
done

echo "${DESTROY}"

if [ -z "${DESTROY}" ];
then 
  export DESTROY=false
elif [ "${DESTROY}" != true ];
then
  echo "Incorrect destory setting passed"
  usage
  exit 0
fi

if [[ "$1" == "-h" ]];
then
  usage
  exit 0
fi

export GROUP=$(id -gn)
export USERNAME=$(whoami)

function install_ansible() {
  echo "Ansible is not installed. Installing Ansible..."
  source /etc/os-release

  if [[ "$ID" == "rhel" || "$ID" == "centos" ]]; then
    sudo yum install -y ansible-core
  elif [[ "$ID" == "ubuntu" ]]; then
    echo "Ansible is not installed. Installing Ansible..."
    sudo apt-get update && sudo apt-get install -y python3-pip
    sudo pip3 install ansible
    pwd
    git clone https://github.com/ansible-collections/kubernetes.core.git && \
    mkdir -p /home/runner/work/.ansible/plugins/modules && \
    cp kubernetes.core/plugins/action/k8s.py /home/runner/work/.ansible/plugins/modules/ 
    ansible-galaxy collection install community.kubernetes
    ansible-galaxy collection install kubernetes.core
    ansible-galaxy collection install cloud.common
    ansible-galaxy collection install community.general
    pip3 install kubernetes || exit $?
    pip3 install openshift || exit $?
    pip3 install jmespath || exit $?

  elif [[ "$ID" == "darwin" ]]; then
    if ! command -v brew &> /dev/null; then
      /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    fi
    brew install ansible
  else
    echo "Unsupported OS: $ID. Please install Ansible manually."
    exit 1
  fi

  echo "Ansible installed successfully."
  whereis ansible
}

function modulecheck(){
  local value=$(eval echo \$${1})
  if [[ $value =~ ^[Yy]$ ]]; then
    run_tags ${1}
  fi
}

echo -e "\n$DOMAIN  $OCP_TOKEN  $STORE_ID\n"

if [ -f $HOME/env.variables ];
then 
  source  $HOME/env.variables
  for p in $(cat $HOME/env.variables)
  do 
      VALUE=$(echo $p | cut -d '=' -f 2)
      ITEM=$(echo $p | cut -d '=' -f 1)
      case $VALUE in
        [Yy]* ) run_tags ${ITEM};;
        [Nn]* ) continue;;
        * ) echo "Please answer yes or no.";;
    esac
  done
  x=$(for i in $(cat ${TMPD}/tags.temp); do echo -n "${i}",; done| sed 's/,$//') ; echo  $x > ${TMPD}/tags
  rm -rf ${TMPD}/tags.temp
else
  tags=( "AMQ_STREAMS" "CONFIGURE_POSTGRES")
  for i in "${tags[@]}"
  do
    modulecheck ${i}

  done
  x=$(for i in $(cat ${TMPD}/tags.temp); do echo -n "${i}",; done| sed 's/,$//') ; echo  $x > ${TMPD}/tags
  rm -rf ${TMPD}/tags.temp

fi

cat >${TMPD}/deploy-quarkus-shop.yml<<YAML
- hosts: localhost
  become: yes
  vars:
    openshift_token: ${OCP_TOKEN}
    openshift_url: https://api.${DOMAIN}:6443
    insecure_skip_tls_verify: true
    default_owner: ${USERNAME}
    default_group: ${GROUP}
    project_namespace: ${DEMO_NS:-quarkusdroneshop-demo}
    cluster_wide_operators: ${CLUSTER_WIDE_OPERATORS:-false}
    delete_deployment: "${DESTROY}"
    domain: ${DOMAIN}
    storeid: ${STORE_ID}
    config_location: "${TMPD}/"
  roles:
    - quarkusdroneshop-ansible
YAML

cat ${TMPD}/deploy-quarkus-shop.yml
sleep 3s 

unameOut="$(uname -s)"
case "${unameOut}" in
    Linux*)     machine=Linux;;
    Darwin*)    machine=Mac;;
    CYGWIN*)    machine=Cygwin;;
    MINGW*)     machine=MinGw;;
    *)          machine="UNKNOWN:${unameOut}"
esac


if [ "${machine}" == 'Linux' ]; then
  if [ -f /bin/ansible ] || [ -f /usr/bin/ansible ] || [ -f /usr/local/bin/ansible ]; then
    if [ "${DESTROY}" == false ]; then
      configure-ansible-and-playbooks
    else
      destory_drone_shop
    fi
  else
    install_ansible
  fi
elif [ "${machine}" == 'Mac' ]; then
  if command -v ansible &> /dev/null; then
    if [ "${DESTROY}" == false ]; then
      configure-ansible-and-playbooks
    else
      destory_drone_shop
    fi
  else
    install_ansible
  fi
else
  echo "Unsupported OS. Please install Ansible manually."
  exit 1
fi
