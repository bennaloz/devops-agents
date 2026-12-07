BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Recinto.psm1') -Force
    $script:BuildPaths = @'
{
  "stime build-ci.yml": ["src/Acme.AI.Stime/**", "src/Acme.AI.Common/**", "Directory.Build.props"],
  "stime-webapp build-ci.yml": ["src/Acme.AI.Stime.WebApp/**", "src/package.json"],
  "gateway build-ci.yml": ["src/*"]
}
'@
}

Describe 'Recinto' {
    It 'le glob si leggono dalle voci nominate, senza doppioni' {
        $g = Get-GlobRecinto -BuildPaths $script:BuildPaths -Chiavi 'stime build-ci.yml', 'stime-webapp build-ci.yml'
        $g | Should -Be @('src/Acme.AI.Stime/**', 'src/Acme.AI.Common/**', 'Directory.Build.props', 'src/Acme.AI.Stime.WebApp/**', 'src/package.json')
    }

    It 'una voce che manca e un errore, non un recinto a meta' {
        { Get-GlobRecinto -BuildPaths $script:BuildPaths -Chiavi 'stime build-ci.yml', 'nessuna build-ci.yml' } | Should -Throw '*nessuna build-ci.yml*'
    }

    It "'**' prende le sottocartelle, '*' no, un file nominato vale solo lui" {
        $g = Get-GlobRecinto -BuildPaths $script:BuildPaths -Chiavi 'stime build-ci.yml', 'gateway build-ci.yml'
        $file = 'src/Acme.AI.Stime/A/B.cs', 'src/Acme.AI.Common/x.cs', 'Directory.Build.props', '/src/package.json',
            'src/Acme.AI.Chat.Api/Program.cs', 'azure-pipelines/stime build-ci.yml', 'Directory.Build.props.bak'
        Get-FileFuoriRecinto -File $file -Glob $g |
            Should -Be @('azure-pipelines/stime build-ci.yml', 'Directory.Build.props.bak', 'src/Acme.AI.Chat.Api/Program.cs')
    }

    It 'il punto di una glob e un punto, non un carattere qualunque' {
        Get-FileFuoriRecinto -File 'DirectoryXBuild.props' -Glob 'Directory.Build.props' | Should -Be @('DirectoryXBuild.props')
    }

    It 'niente fuori: nessun allegato; un errore: lo dice' {
        Format-AllegatoRecinto @{ File = @() } 'stime' | Should -BeNullOrEmpty
        Format-AllegatoRecinto $null 'stime' | Should -BeNullOrEmpty
        Format-AllegatoRecinto @{ Errore = 'build-paths.json non c e' } 'stime' | Should -BeLike '*NON verificato: build-paths.json non c e*'
    }
}
