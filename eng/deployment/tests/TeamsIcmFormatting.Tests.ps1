BeforeDiscovery {
  $runStagingTests = $env:TEAMS_ICM_FORMAT_TEST_SUBSCRIPTION -and $env:TEAMS_ICM_FORMAT_TEST_RESOURCE_GROUP
}

Describe 'Teams-to-IcM formatting in staging' -Skip:(!$runStagingTests) {
  BeforeAll {
    $ErrorActionPreference = 'Stop'
    $subscription = $env:TEAMS_ICM_FORMAT_TEST_SUBSCRIPTION
    $group = $env:TEAMS_ICM_FORMAT_TEST_RESOURCE_GROUP
    $az = Get-Command az -ErrorAction Stop
    $token = & $az.Source account get-access-token --subscription $subscription --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or !$token) {
      throw 'Unable to obtain an Azure management token for the test subscription.'
    }
    $headers = @{ Authorization = "Bearer $token" }
    $groupId = "/subscriptions/$subscription/resourceGroups/$group"
    $groupResource = Invoke-RestMethod "https://management.azure.com$groupId`?api-version=2021-04-01" -Headers $headers
    if ($groupResource.tags.Environment -ne 'Staging') {
      throw 'Formatting tests require a dedicated resource group tagged Environment=Staging.'
    }

    $connectionName = 'teams-icm-format-conversion'
    $connectionId = "$groupId/providers/Microsoft.Web/connections/$connectionName"
    $managedApiId = "/subscriptions/$subscription/providers/Microsoft.Web/locations/$($groupResource.location)/managedApis/conversionservice"
    $connectionUrl = "https://management.azure.com$connectionId`?api-version=2016-06-01"
    $existingConnection = Invoke-WebRequest $connectionUrl -Headers $headers -SkipHttpErrorCheck
    if ($existingConnection.StatusCode -eq 404) {
      $connection = @{
        location = $groupResource.location
        tags = @{ Environment = 'Staging'; Purpose = 'Teams-IcM formatting test' }
        properties = @{ displayName = $connectionName; api = @{ id = $managedApiId } }
      } | ConvertTo-Json -Depth 10 -Compress
      $null = Invoke-RestMethod $connectionUrl -Method Put -Headers $headers -ContentType 'application/json' `
        -Body ([Text.Encoding]::UTF8.GetBytes($connection))
    } elseif ($existingConnection.StatusCode -eq 200) {
      $connection = $existingConnection.Content | ConvertFrom-Json
      if ($connection.properties.api.id -ne $managedApiId) {
        throw 'The existing test connection does not use the Content Conversion API.'
      }
    } else {
      throw "Unable to inspect the test connection: HTTP $($existingConnection.StatusCode)."
    }

    $root = Join-Path $PSScriptRoot '..'
    $definition = Get-Content (Join-Path $root 'teams-icm.workflow.json') -Raw | ConvertFrom-Json -AsHashtable
    $converter = $definition.actions.Convert_Message_Body
    if ($converter.actions.Count -ne 2 -or $converter.else.actions.Count -ne 1 -or
        $converter.actions.Convert_Html_To_Text.type -ne 'ApiConnection' -or
        $converter.actions.Convert_Html_To_Text.inputs.path -ne '/html2text') {
      throw 'Unexpected conversion actions; inspect the test harness before running it.'
    }
    $names = @(
      'Compose_Message', 'Compose_Teams_Message_Url', 'Initialize_Plain_Text', 'Convert_Message_Body',
      'Compose_Html_Link_Matching_Source', 'Find_Html_Link_Candidates', 'Resolve_Html_Link_Targets',
      'Filter_Unresolved_Html_Links', 'Normalize_Html_Link_Segments', 'Compose_Raw_Plain_Text',
      'Compose_Search_Text', 'Compose_Plain_Text', 'Compose_Is_Structured', 'Compose_Freeform_Title',
      'Filter_Matching_Playbooks', 'Compose_Selected_Playbook', 'Compose_Title', 'Compose_Who',
      'Compose_Impact', 'Compose_Affected_Infrastructure', 'Compose_Evidence', 'Compose_Requested_Action',
      'Compose_Reporter', 'Compose_Severity', 'Validate_Intake'
    )
    $actions = [ordered]@{}
    foreach ($name in $names) {
      if (!$definition.actions.ContainsKey($name)) {
        throw "The source workflow no longer contains $name."
      }
      $actions[$name] = $definition.actions[$name]
    }
    $definition.actions = $actions
    $definition.triggers.Process_Teams_Message.Remove('runtimeConfiguration')
    $actions.Initialize_Plain_Text.runAfter = @{ Compose_Message = @('Succeeded') }
    $description = $actions.Validate_Intake.actions.Compose_IcM_Description
    $actions.Validate_Intake.actions = [ordered]@{
      Compose_IcM_Description = $description
      Return_Valid_Result = @{
        type = 'Response'
        kind = 'Http'
        inputs = @{
          statusCode = 200
          body = @{
            description = "@outputs('Compose_IcM_Description')"
            raw = "@outputs('Compose_Raw_Plain_Text')"
            title = "@outputs('Compose_Title')"
            impact = "@outputs('Compose_Impact')"
            evidence = "@outputs('Compose_Evidence')"
            structured = "@outputs('Compose_Is_Structured')"
            who = "@outputs('Compose_Who')"
            affected = "@outputs('Compose_Affected_Infrastructure')"
            requestedAction = "@outputs('Compose_Requested_Action')"
            reporter = "@outputs('Compose_Reporter')"
            severity = "@outputs('Compose_Severity')"
            playbook = "@outputs('Compose_Selected_Playbook')?['name']"
          }
        }
        runAfter = @{ Compose_IcM_Description = @('Succeeded') }
      }
    }
    $actions.Validate_Intake.else.actions = @{
      Return_Invalid_Result = @{
        type = 'Response'
        kind = 'Http'
        inputs = @{ statusCode = 400; body = @{ error = 'Intake validation failed.' } }
      }
    }
    $context = Get-Content (Join-Path $root 'teams-icm-operational-context.json') -Raw | ConvertFrom-Json -AsHashtable
    $workflowId = "$groupId/providers/Microsoft.Logic/workflows/teams-icm-format-test"
    $workflowUrl = "https://management.azure.com$workflowId`?api-version=2019-05-01"
    $existingWorkflow = Invoke-WebRequest $workflowUrl -Headers $headers -SkipHttpErrorCheck
    if ($existingWorkflow.StatusCode -eq 200) {
      $existing = $existingWorkflow.Content | ConvertFrom-Json
      if ($existing.tags.Environment -ne 'Staging' -or $existing.tags.Purpose -ne 'Isolated formatting test') {
        throw 'The existing test workflow is not tagged as an isolated staging formatting test.'
      }
    } elseif ($existingWorkflow.StatusCode -ne 404) {
      throw "Unable to inspect the test workflow: HTTP $($existingWorkflow.StatusCode)."
    }

    $resource = @{
      location = $groupResource.location
      tags = @{ Environment = 'Staging'; Purpose = 'Isolated formatting test'; WorkItem = '13922' }
      properties = @{
        state = 'Enabled'
        definition = $definition
        parameters = @{
          '$connections' = @{ value = @{ conversionservice = @{
            connectionId = $connectionId
            connectionName = $connectionName
            id = $managedApiId
          } } }
          storageTableEndpoint = @{ value = 'https://example.invalid/' }
          storageTableName = @{ value = 'Unused' }
          teamId = @{ value = 'test-team' }
          channelId = @{ value = 'test-channel' }
          icmProviderEndpoint = @{ value = 'https://example.invalid/' }
          icmProviderAudience = @{ value = 'https://example.invalid/' }
          icmConnectorId = @{ value = 'test-connector' }
          icmRoutingRuleId = @{ value = 'test-rule' }
          defaultSeverity = @{ value = 3 }
          operationalContext = @{ value = $context }
        }
      }
    } | ConvertTo-Json -Depth 100 -Compress
    $null = Invoke-RestMethod $workflowUrl -Method Put -Headers $headers -ContentType 'application/json' `
      -Body ([Text.Encoding]::UTF8.GetBytes($resource))
    $callback = Invoke-RestMethod "https://management.azure.com$workflowId/triggers/Process_Teams_Message/listCallbackUrl?api-version=2019-05-01" `
      -Method Post -Headers $headers
    if (!$callback.value) {
      throw 'The staging workflow did not return a callback URL.'
    }

    function Invoke-FormattingCase([string] $contentType, [string] $content, [string] $webUrl = '') {
      $message = @{
        id = '13922-test-1'
        createdDateTime = '2026-12-03T16:00:00Z'
        from = @{ user = @{ displayName = 'Synthetic Test' } }
        subject = ''
        webUrl = $webUrl
        body = @{ contentType = $contentType; content = $content }
      }
      $body = @{ message = $message } | ConvertTo-Json -Depth 20 -Compress
      $response = Invoke-WebRequest -Method Post -Uri $callback.value -ContentType 'application/json' `
        -Body ([Text.Encoding]::UTF8.GetBytes($body)) -SkipHttpErrorCheck
      @{ status = $response.StatusCode; body = ($response.Content | ConvertFrom-Json -AsHashtable) }
    }
  }

  It 'renders a free-form HTML request once and retains links and paragraphs' {
    $html = '<p>UNIQUE_REQUEST: Investigate <a href="https://example.com/build?one=1&amp;two=2">the build</a>.</p><p>Second paragraph.</p>'
    $result = Invoke-FormattingCase 'html' $html 'https://teams.example.com/thread/1'
    $result.status | Should -Be 200
    $result.body.structured | Should -BeFalse
    $result.body.description | Should -Match 'the build https://example.com/build\?one=1&two=2'
    ([regex]::Matches($result.body.description, 'UNIQUE_REQUEST')).Count | Should -Be 1
    $result.body.description | Should -Match "`n`nSecond paragraph\."
    $result.body.description | Should -Match 'https://teams\.example\.com/thread/1'
    $result.body.description | Should -Not -Match '<a '
  }

  It 'preserves plain text containing angle brackets and entity-like text' {
    $plain = 'Literal 2 < 5 and 7 > 3; keep &amp; and [https://example.com] unchanged.'
    $result = Invoke-FormattingCase 'text' $plain
    $result.status | Should -Be 200
    $result.body.raw | Should -BeExactly $plain
    $result.body.description | Should -Match ([regex]::Escape($plain))
  }

  It 'does not truncate a free-form title at the converter line width' {
    $title = ('A long title with several words that remain together despite converter wrapping. ' * 2) + 'TITLE_END'
    $result = Invoke-FormattingCase 'html' "<p>$title</p><p>Additional details.</p>"
    $result.status | Should -Be 200
    $result.body.title | Should -BeExactly $title
  }

  It 'does not leave a closing bracket attached to a real Teams link' {
    $html = '<p>Created <a href="https://portal.microsofticm.com/imp/v5/incidents/details/873859691/summary">IcM 873859691</a> and routed it to DDFun Customer Requests.</p>'
    $result = Invoke-FormattingCase 'html' $html
    $result.status | Should -Be 200
    $result.body.raw | Should -Match 'IcM 873859691\s+https://portal\.microsofticm\.com/imp/v5/incidents/details/873859691/summary(?=\s|$)'
    $result.body.raw | Should -Not -Match 'summary\]'
  }

  It 'preserves ordinary brackets while normalizing multiple converted links' {
    $html = '<p>Keep [work item 123]. <a href="https://example.com/first">First</a> and <a href="http://example.org/second">second</a>. Keep [notes].</p>'
    $result = Invoke-FormattingCase 'html' $html
    $result.status | Should -Be 200
    $result.body.raw | Should -Match '\[work item 123\]'
    $result.body.raw | Should -Match '\[notes\]'
    $result.body.raw | Should -Match 'https://example\.com/first(?=\s|$)'
    $result.body.raw | Should -Match 'http://example\.org/second(?=\s|$)'
    $result.body.raw | Should -Not -Match '\[https?://'
  }

  It 'preserves encoded URL characters and unmatched literal brackets' {
    $html = '<p>Keep [unfinished. <a href="https://example.com/api?filter%5B%5D=ready">Search</a> after [notes].</p>'
    $result = Invoke-FormattingCase 'html' $html
    $result.status | Should -Be 200
    $result.body.raw | Should -Match '\[unfinished\.'
    $result.body.raw | Should -Match 'https://example\.com/api\?filter%5B%5D=ready(?=\s|$)'
    $result.body.raw | Should -Match '\[notes\]'
  }

  It 'preserves literal brackets within converted link targets' {
    $html = '<p><a href="https://example.com/a[1]">Path</a>, <a href="http://[2001:db8::1]/hello">IPv6</a>, and <a href="https://example.com/x]y">Query</a>.</p>'
    $result = Invoke-FormattingCase 'html' $html
    $result.status | Should -Be 200
    $result.body.raw | Should -Match 'https://example\.com/a\[1\](?=\s|$)'
    $result.body.raw | Should -Match 'http://\[2001:db8::1\]/hello(?=\s|$)'
    $result.body.raw | Should -Match 'https://example\.com/x\]y(?=\s|$)'
    $result.body.raw | Should -Not -Match '\[https?://'
  }

  It 'separates adjacent bracketed notes from a converted link' {
    $html = '<p><a href="https://example.com/a[1]">Link</a>[notes]</p>'
    $result = Invoke-FormattingCase 'html' $html
    $result.status | Should -Be 200
    $result.body.raw | Should -Match 'https://example\.com/a\[1\]\s+\[notes\]'
  }

  It 'resolves a single-quoted link with an HTML-escaped query' {
    $html = "<p><a href='https://example.com/?tag[0]=x&amp;mode=full'>Query</a>.</p>"
    $result = Invoke-FormattingCase 'html' $html
    $result.status | Should -Be 200
    $result.body.raw | Should -Match 'https://example\.com/\?tag\[0\]=x&mode=full(?=\s|$)'
    $result.body.description | Should -Not -Match 'Some links could not be normalized'
  }

  It 'resolves quoted targets regardless of attribute casing and spacing' {
    $html = '<p><a HREF = "https://example.com/a[1]">Link</a>[notes]</p>'
    $result = Invoke-FormattingCase 'html' $html
    $result.status | Should -Be 200
    $result.body.raw | Should -Match 'https://example\.com/a\[1\]\s+\[notes\]'
    $result.body.description | Should -Not -Match 'Some links could not be normalized'
  }

  It 'preserves ambiguous bracketed links and warns readers' {
    $html = '<p><a HREF = "https://example.com/x]y">One</a> and <a href="https://example.com/x]z">Two</a>.</p>'
    $result = Invoke-FormattingCase 'html' $html
    $result.status | Should -Be 200
    $result.body.raw | Should -Match '\[https://example\.com/x\]y\]'
    $result.body.raw | Should -Match '\[https://example\.com/x\]z\]'
    $result.body.description | Should -Match 'Some links could not be normalized'
  }

  It 'preserves wrapped structured fields, evidence links, and request metadata' {
    $longUrl = 'https://example.com/' + ('a' * 100)
    $impact = 'A structured request has a deliberately long impact description that wraps at the conversion service line limit and ends with IMPACT_END.'
    $structured = @(
      '<p>Title: Structured request</p>'
      '<p>Who/customer affected: Example team</p>'
      "<p>Impact: $impact</p>"
      '<p>Affected service/infrastructure: Example pool</p>'
      "<p>Evidence or build/job URL: <a href=`"$longUrl`">Build log</a></p>"
      '<p>Requested action: Investigate the failure</p>'
      '<p>Reporter: Synthetic reporter</p>'
      '<p>Severity: 4</p>'
    ) -join ''
    $result = Invoke-FormattingCase 'html' $structured
    $result.status | Should -Be 200
    $result.body.structured | Should -BeTrue
    $result.body.title | Should -BeExactly 'Structured request'
    $result.body.impact | Should -Match 'IMPACT_END'
    $result.body.evidence | Should -Match ([regex]::Escape($longUrl))
    $result.body.who | Should -BeExactly 'Example team'
    $result.body.affected | Should -BeExactly 'Example pool'
    $result.body.requestedAction | Should -BeExactly 'Investigate the failure'
    $result.body.reporter | Should -BeExactly 'Synthetic reporter'
    $result.body.severity | Should -BeExactly '4'
    ([regex]::Matches($result.body.description, 'IMPACT_END')).Count | Should -Be 1
  }

  It 'matches a playbook when its keywords wrap across lines' {
    $result = Invoke-FormattingCase 'html' "<p>$('x' * 70) service connection</p>"
    $result.status | Should -Be 200
    $result.body.raw | Should -Match "service`nconnection"
    $result.body.playbook | Should -BeExactly 'Service Connection Remediation'
  }

  It 'recognizes a severity when its keywords wrap across lines' {
    $result = Invoke-FormattingCase 'html' "<p>$('x' * 75) sev 4</p>"
    $result.status | Should -Be 200
    $result.body.raw | Should -Match "sev`n4"
    $result.body.severity | Should -BeExactly '4'
  }

  It 'preserves existing keyword matching for plain-text line breaks' {
    $result = Invoke-FormattingCase 'text' "service`nconnection and sev`n4"
    $result.status | Should -Be 200
    $result.body.playbook | Should -BeExactly 'DDFun customer request intake'
    $result.body.severity | Should -BeExactly '3'
  }

  It 'rejects an empty request' {
    $result = Invoke-FormattingCase 'html' '  '
    $result.status | Should -Be 400
  }
}
