# Jenkins controller, configured entirely as code (JCasC + Job DSL). No setup wizard,
# no executors on the controller: every build runs on the devsecops agent.
FROM jenkinsciinfra/jenkins-lts:2.3.14-2.516.1@sha256:6d198599303b2b096dce0934e920897ab8d4e3debfda14566fec28c7de718f85

COPY plugins.txt /usr/share/jenkins/ref/plugins.txt
# RUN jenkins-plugin-cli --plugin-file /usr/share/jenkins/ref/plugins.txt

COPY casc.yaml /var/jenkins_casc/casc.yaml
ENV CASC_JENKINS_CONFIG=/var/jenkins_casc/casc.yaml \
    JAVA_OPTS="-Djenkins.install.runSetupWizard=false -Dhudson.model.DirectoryBrowserSupport.CSP=\"sandbox allow-scripts allow-same-origin; default-src 'none'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; font-src 'self' data:\""
