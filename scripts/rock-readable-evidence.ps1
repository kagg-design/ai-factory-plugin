#requires -Version 7.6
# Model readers truncate long JSON string lines. Preserve the original snapshot
# and expose a bounded-line UTF-8 view of exactly that captured source material.
function ConvertTo-FactoryRockReadableText {
    param([string]$Text)
    $lines=New-Object 'Collections.Generic.List[string]'
    foreach($line in @($Text -split '\r?\n')){
        if($line.Length -le 1500){$lines.Add($line);continue}
        for($offset=0;$offset -lt $line.Length;$offset+=1500){
            if($offset){$lines.Add('[native view: continuation of the same original source line]')}
            $lines.Add($line.Substring($offset,[Math]::Min(1500,$line.Length-$offset)))
        }
    }
    return $lines -join "`n"
}

function Get-FactoryRockReadableSources {
    param($Configuration,[string]$EpicGid,$Memory)
    $root=Join-Path (Get-FactoryRockPaths $Configuration $EpicGid).root 'sources'
    $current=@((Get-FactoryNestedValue (Get-FactoryNestedValue $Memory 'migration') 'currentSources' @()))
    if(-not $current.Count){$current=@((Get-FactoryNestedValue $Memory 'sources' @()))}
    foreach($path in $current){
        $absolute=[IO.Path]::GetFullPath([string]$path)
        if(-not $absolute.StartsWith($root.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase) -or ((Get-Item -Force -LiteralPath $absolute).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Readable evidence must derive from this goal source directory.'}
        $snapshot=Read-FactoryJson $absolute
        $content=[string](Get-FactoryNestedValue $snapshot 'content')
        $hash=Get-FactoryTextSha256 $content
        if($hash -cne [IO.Path]::GetFileNameWithoutExtension($absolute)){throw 'Source snapshot content differs from its recorded identity.'}
        $readPath=Join-Path $root "$hash.readable.txt"
        $text=ConvertTo-FactoryRockReadableText $content
        if(Test-Path -LiteralPath $readPath){
            if(((Get-Item -Force -LiteralPath $readPath).Attributes -band [IO.FileAttributes]::ReparsePoint) -or [IO.File]::ReadAllText($readPath) -cne $text){throw 'Readable evidence copy differs from its original source.'}
        }else{
            [IO.File]::WriteAllText($readPath,$text,(New-Object Text.UTF8Encoding($false)))
        }
        [pscustomobject]@{snapshotPath=$absolute;readPath=$readPath;sourceFile=[string](Get-FactoryNestedValue $snapshot 'sourceFile');sourceHash=$hash;longLinesMarked=$text -cne $content}
    }
}
