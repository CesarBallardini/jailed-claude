@{
    Severity     = @('Error', 'Warning', 'Information')
    ExcludeRules = @(
        # jail.ps1 is a command-line tool: Write-Host is its user interface.
        'PSAvoidUsingWriteHost',
        # -WhatIf is handled once, by Invoke-Change, instead of ShouldProcess in every
        # function; the tests check that -WhatIf writes nothing.
        'PSUseShouldProcessForStateChangingFunctions',
        # Plural nouns say what these return: several files, templates, members, values.
        'PSUseSingularNouns'
    )
}
