Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes

function Find-AppWindow([int]$ProcessId) {
    $element = [Windows.Automation.AutomationElement]
    $windows = $element::RootElement.FindAll([Windows.Automation.TreeScope]::Children, [Windows.Automation.AndCondition]::new(
        [Windows.Automation.PropertyCondition]::new($element::ProcessIdProperty, $ProcessId),
        [Windows.Automation.PropertyCondition]::new($element::ControlTypeProperty, [Windows.Automation.ControlType]::Window)))
    $menu = [Windows.Automation.PropertyCondition]::new($element::AutomationIdProperty, 'NavReportBug')
    foreach ($window in $windows) { if ($window.FindFirst([Windows.Automation.TreeScope]::Descendants, $menu)) { return $window } }
}
