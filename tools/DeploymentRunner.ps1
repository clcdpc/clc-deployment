# Deployment and commissioning share these organization groups across applications.
function Get-ClcDeploymentRunnerGroup {
    param($Channel)
    if ($Channel -is [string]) {
        if ($Channel.Equals('DEV')) { return 'clc-deployment-dev' }
        if ($Channel.Equals('Production')) { return 'clc-deployment-production' }
    }
    throw 'Expected deployment channel DEV or Production.'
}
