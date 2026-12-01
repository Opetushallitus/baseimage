#!/bin/bash
#
set -e

BASEPATH="/home/oph"
CONFIGPATH="/home/oph/oph-environment"
VARS="${CONFIGPATH}/opintopolku.yml"
LOGPATH="${CONFIGPATH}/log"

echo "Copying templates to home directory"
cp -vr /etc/oph/. ${BASEPATH}

echo "Downloading environment-specific properties"
env_config_path=${ENV_CONFIG_S3_PATH:-/services/}
env_config_version=${ENV_CONFIG_VERSION:-latest}
aws s3 cp s3://${ENV_BUCKET}${env_config_path}${env_config_version}/ ${CONFIGPATH}/ --recursive --exclude "templates/*"

# append SSM parameters to $VARS
ssm_vars=$(env | grep ssm_ || test ${?} = 1)
for ssm_var in ${ssm_vars}; do
  var_name=$(echo "${ssm_var}" | sed "s/ssm_//g" | cut -d "=" -f 1)
  var_value=$(echo "${ssm_var}" | cut -d "=" -f 2-)
  echo "${var_name}: \"${var_value}\"" >> "${VARS}"
done

mkdir -p ${BASEPATH}/oph-configuration
cp -vr ${CONFIGPATH}/* ${BASEPATH}/oph-configuration/

echo "Overwriting with AWS-specific configs..."
for AWS_TEMPLATE in `find ${BASEPATH}/ -name "*.template.aws"`
do
  ORIGINAL_TEMPLATE=`echo ${AWS_TEMPLATE} | sed "s/\.aws//g"`
  cp -v ${AWS_TEMPLATE} ${ORIGINAL_TEMPLATE}
done

echo "Processing configuration files..."
for tpl in `find ${BASEPATH}/ -name "*.template"`
do
  target=`echo ${tpl} | sed "s/\.template//g"`
  echo "Prosessing ${tpl} -> ${target}"
  j2 ${tpl} ${VARS} > ${target}
  chmod 0755 ${target}
done

echo "Copying keystore file to home directory"
cp ${JAVA_HOME}/lib/security/cacerts /home/oph/

export LC_CTYPE=fi_FI.UTF-8
export JAVA_TOOL_OPTIONS='-Dfile.encoding=UTF-8'
export JMX_PORT=1133

echo "Starting Prometheus node_exporter..."
nohup /usr/local/bin/node_exporter > /home/oph/node_exporter.log  2>&1 &

if [ ${DEBUG_ENABLED} == "true" ]; then
  echo "JDWP debugging enabled..."
  DEBUG_PARAMS=" -agentlib:jdwp=transport=dt_socket,address=*:1233,server=y,suspend=n"
else
  echo "JDWP debugging disabled..."
  DEBUG_PARAMS=""
fi

if [ ${TRACE_ENABLED} == "true" ]; then
  echo "OTEL enabled..."
  TRACE_PARAMS=" -javaagent:/usr/local/bin/aws-opentelemetry-agent.jar"
else
  echo "OTEL disabled..."
  TRACE_PARAMS=""
fi

echo "Using java options: ${JAVA_OPTS}"
echo "Using secret java options: ${SECRET_JAVA_OPTS}"

STANDALONE_JAR=/usr/local/bin/${NAME}.jar
if [ ! -f "${STANDALONE_JAR}" ]; then
  echo "Fatal error: No fatjar found, exiting!"
  exit 1
fi

echo "Starting standalone application... ${NAME}"

# Service-specific boot-time exceptions
if [ ${NAME} == "suoritusrekisteri" ]; then
    echo "Create common.properties"
    cp -fv ${BASEPATH}/oph-configuration/${NAME}.properties ${BASEPATH}/oph-configuration/common.properties

    YTLCERT="${CONFIGPATH}/suoritusrekisteri/ytlqa.crt"
    if [ -f "${YTLCERT}" ]; then
	echo "Installing YTL certificate for suoritusrekisteri"
	TRUSTSTORE_PWD=$(grep "java_cacerts_pwd" /home/oph/oph-environment/opintopolku.yml | cut -d ":" -f 2 | sed "s/^ *//g")
	keytool -import -noprompt -trustcacerts -alias ytl_qa_cert -storepass ${TRUSTSTORE_PWD} -keystore /home/oph/cacerts -file ${YTLCERT}
    fi
elif [ ${NAME} == "ataru-hakija" ]; then
    export ATARU_HTTP_PORT=8080
    export CONFIG=/home/oph/oph-configuration/config.edn
    export CONFIGDEFAULTS=/home/oph/oph-configuration/config.edn
    export APP="ataru-hakija"
elif [ ${NAME} == "ataru-editori" ]; then
    export ATARU_HTTP_PORT=8080
    export CONFIG=/home/oph/oph-configuration/config.edn
    export CONFIGDEFAULTS=/home/oph/oph-configuration/config.edn
    export APP="ataru-editori"
elif [ ${NAME} == "yki" ]; then
  echo "Installing custom certificates for YKI"
  SOLKICA="${CONFIGPATH}/yki/yki.jyu.fi.ca"
  SOLKICRT="${CONFIGPATH}/yki/yki.jyu.fi.crt"
  TRUSTSTORE_PWD=$(grep "java_cacerts_pwd" /home/oph/oph-environment/opintopolku.yml | cut -d ":" -f 2 | sed "s/^ *//g")
  if [ -f "${SOLKICA}" ]; then
echo "Installing SOLKI intermediate certificate for YKI"
keytool -import -noprompt -trustcacerts -alias yki_solki_ca -storepass ${TRUSTSTORE_PWD} -keystore /home/oph/cacerts -file ${SOLKICA}
  fi
  if [ -f "${SOLKICRT}" ]; then
echo "Installing SOLKI certificate for YKI"
keytool -import -noprompt -trustcacerts -alias yki_solki_crt -storepass ${TRUSTSTORE_PWD} -keystore /home/oph/cacerts -file ${SOLKICRT}
  fi
fi

export HOME="/home/oph"
export LOGS="${HOME}/logs"

if [[ "X${DONT_INCLUDE_DEFAULT_CONFIG}" == X && ! "${NAME}" =~ ^ovara ]]; then
    JAVA_OPTS="$JAVA_OPTS -Duser.home=${HOME}"
    JAVA_OPTS="$JAVA_OPTS -Djavax.net.ssl.trustStore=${HOME}/cacerts"
    JAVA_OPTS="$JAVA_OPTS -DHOSTNAME=`hostname`"
    JAVA_OPTS="$JAVA_OPTS -Djava.security.egd=file:/dev/urandom"
    JAVA_OPTS="$JAVA_OPTS -Djava.net.preferIPv4Stack=true"
    JAVA_OPTS="$JAVA_OPTS -Dfile.encoding=UTF-8"
    JAVA_OPTS="$JAVA_OPTS -Djava.rmi.server.hostname=localhost"
    JAVA_OPTS="$JAVA_OPTS -D${NAME}.properties=${HOME}/oph-configuration/${NAME}.properties"
fi

if [[ "X${DONT_INCLUDE_LOGBACK_CONFIG}" == X && ! "${NAME}" =~ ^ovara ]]; then
    JAVA_OPTS="$JAVA_OPTS -Dlogback.access=${LOGPATH}/logback-access.xml"
    JAVA_OPTS="$JAVA_OPTS -Dlogbackaccess.configurationFile=${LOGPATH}/logback-access.xml"
    if [ ${NAME} == "liiteri" ]; then
	JAVA_OPTS="$JAVA_OPTS -Dlogback.configurationFile=${LOGPATH}/logback-liiteri.xml"
    elif [ ${NAME} == "virkailijan-tyopoyta" ] || [ ${NAME} == "oti" ]; then
	JAVA_OPTS="$JAVA_OPTS -Dlogback.configurationFile=${HOME}/oph-configuration/logback.xml"
    elif [ ${NAME} == "oma-opintopolku" ] || [ ${NAME} == "ohjausparametrit" ] || [ ${NAME} == "sijoittelu-service" ] || [ ${NAME} == "valintalaskenta-ui" ] || [ ${NAME} == "valintalaskenta" ] || [ ${NAME} == "valintaperusteet-ui" ] || [ ${NAME} == "valintaperusteet-service" ] || [ ${NAME} == "valintalaskentakoostepalvelu" ] || [ ${NAME} == "lokalisointi" ]; then
	echo "${NAME}"
    else
	# at least hakuperusteet seems to need this
	JAVA_OPTS="$JAVA_OPTS -Dlogback.configurationFile=${LOGPATH}/logback-standalone.xml"
    fi
fi

INCLUDE_DEBUGGER_CONFIG=false
if [ "X${DONT_INCLUDE_DEBUGGER_CONFIG}" == X ]; then
    INCLUDE_DEBUGGER_CONFIG=true
    if [[ "${NAME}" =~ ^ovara ]]; then
	INCLUDE_DEBUGGER_CONFIG=false
	# ovara-backend on poikkeus: sille jmx halutaan päälle
	if [ "${NAME}" == "ovara-backend" ]; then
	    INCLUDE_DEBUGGER_CONFIG=true
	fi
    fi
fi

if [ "${INCLUDE_DEBUGGER_CONFIG}" == true ]; then
    JAVA_OPTS="$JAVA_OPTS -Dcom.sun.management.jmxremote"
    JAVA_OPTS="$JAVA_OPTS -Dcom.sun.management.jmxremote.authenticate=false"
    JAVA_OPTS="$JAVA_OPTS -Dcom.sun.management.jmxremote.ssl=false"
    JAVA_OPTS="$JAVA_OPTS -Dcom.sun.management.jmxremote.port=${JMX_PORT}"
    JAVA_OPTS="$JAVA_OPTS -Dcom.sun.management.jmxremote.rmi.port=${JMX_PORT}"
    JAVA_OPTS="$JAVA_OPTS -Dcom.sun.management.jmxremote.local.only=false"
    JAVA_OPTS="$JAVA_OPTS -javaagent:/usr/local/bin/jmx_prometheus_javaagent.jar=1134:/etc/prometheus.yaml"
fi

if [[ "X${DONT_INCLUDE_MEMORY_LOGS_CONFIG}" == X && ! "${NAME}" =~ ^ovara ]]; then
    JAVA_OPTS="$JAVA_OPTS -Xlog:gc*:file=${LOGS}/${NAME}_gc.log:uptime:filecount=10,filesize=10m"
    JAVA_OPTS="$JAVA_OPTS -XX:ErrorFile=${LOGS}/${NAME}_hs_err.log"
fi

# ovara-backend on poikkeus muihin ovara-kontteihin: sille heap dump halutaan päälle
if [[ "X${DONT_INCLUDE_MEMORY_MANAGEMENT_CONFIG}" == X && ( ! "${NAME}" =~ ^ovara || "${NAME}" == "ovara-backend" ) ]]; then
    JAVA_OPTS="$JAVA_OPTS -XX:+HeapDumpOnOutOfMemoryError"
    JAVA_OPTS="$JAVA_OPTS -XX:HeapDumpPath=/tmp/heap_dump.hprof"
    JAVA_OPTS="$JAVA_OPTS -XX:OnOutOfMemoryError='aws s3 mv /tmp/heap_dump.hprof s3://${ENV_NAME}-crash-dumps/${NAME}/`date +%F_%T`.hprof --no-progress ; kill -9 %p'"
fi

JAVA_OPTS="$JAVA_OPTS ${TRACE_PARAMS}"
JAVA_OPTS="$JAVA_OPTS ${SECRET_JAVA_OPTS}"
JAVA_OPTS="$JAVA_OPTS ${DEBUG_PARAMS}"

JAVA_CMD="java ${JAVA_OPTS} -jar ${STANDALONE_JAR}"
echo $JAVA_CMD | tee /home/oph/java-cmd.txt
eval $JAVA_CMD
