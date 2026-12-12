function Set-TweakSectionLayout($Window){
    $compact=[Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::AutomationIdProperty,'WindowsTweakCompactSection')
    if(-not $Window.FindFirst([Windows.Automation.TreeScope]::Descendants,$compact)){return}
    $frame=$Window.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern)
    $frame.SetWindowVisualState([Windows.Automation.WindowVisualState]::Normal)
    $transform=$Window.GetCurrentPattern([Windows.Automation.TransformPattern]::Pattern)
    $transform.Resize(1440,1080)
}
