; Keep existing per-user NSIS installations in place when the product name changes.
; Tauri derives both registration paths from the name. The executable stays the same.
!define OLD_STUDIO_PRODUCT "Audacity Studio Preview"
!define OLD_STUDIO_UNINSTALL "Software\Microsoft\Windows\CurrentVersion\Uninstall\${OLD_STUDIO_PRODUCT}"

!macro NSIS_HOOK_PREINSTALL
  ; Respect a different install directory or an existing installation under the new name.
  ReadRegStr $0 SHCTX "${MANUPRODUCTKEY}" ""
  ReadRegStr $1 SHCTX "${MANUKEY}\${OLD_STUDIO_PRODUCT}" ""
  ReadRegStr $2 SHCTX "${OLD_STUDIO_UNINSTALL}" "MainBinaryName"
  ${If} $0 == ""
  ${AndIf} $1 != ""
  ${AndIf} $2 == "${MAINBINARYNAME}.exe"
  ${AndIf} $INSTDIR == "$LOCALAPPDATA\${PRODUCTNAME}"
  ${AndIf} ${FileExists} "$1\${MAINBINARYNAME}.exe"
    StrCpy $INSTDIR "$1"
    SetOutPath "$INSTDIR"
  ${EndIf}
!macroend

!macro MigrateStudioShortcut folder
  !insertmacro IsShortcutTarget "${folder}\${OLD_STUDIO_PRODUCT}.lnk" "$INSTDIR\${MAINBINARYNAME}.exe"
  Pop $0
  ${If} $0 == 1
    ${If} ${FileExists} "${folder}\${PRODUCTNAME}.lnk"
      !insertmacro IsShortcutTarget "${folder}\${PRODUCTNAME}.lnk" "$INSTDIR\${MAINBINARYNAME}.exe"
      Pop $0
      ${If} $0 == 1
        Delete "${folder}\${OLD_STUDIO_PRODUCT}.lnk"
      ${EndIf}
    ${Else}
      Rename "${folder}\${OLD_STUDIO_PRODUCT}.lnk" "${folder}\${PRODUCTNAME}.lnk"
    ${EndIf}
  ${EndIf}
!macroend

!macro NSIS_HOOK_POSTINSTALL
  ; Retire only the registration for this same executable, once the new entry exists.
  ReadRegStr $0 SHCTX "${MANUKEY}\${OLD_STUDIO_PRODUCT}" ""
  ReadRegStr $1 SHCTX "${OLD_STUDIO_UNINSTALL}" "MainBinaryName"
  ReadRegStr $2 SHCTX "${UNINSTKEY}" "InstallLocation"
  ${If} $0 == "$INSTDIR"
  ${AndIf} $1 == "${MAINBINARYNAME}.exe"
  ${AndIf} $2 == "$\"$INSTDIR$\""
    DeleteRegKey SHCTX "${OLD_STUDIO_UNINSTALL}"
    DeleteRegValue SHCTX "${MANUKEY}\${OLD_STUDIO_PRODUCT}" ""
    DeleteRegKey /ifempty SHCTX "${MANUKEY}\${OLD_STUDIO_PRODUCT}"
    !insertmacro MigrateStudioShortcut "$SMPROGRAMS"
    !insertmacro MigrateStudioShortcut "$DESKTOP"
  ${EndIf}
!macroend
