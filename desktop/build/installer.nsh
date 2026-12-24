; Keep electron-builder's assisted MUI2 wizard, upgrade and install logic.
; The stock assisted wizard has no welcome page unless this macro is present.
; Use its own update-page guard, so automatic/silent upgrades are untouched.
!macro customWelcomePage
  !insertmacro skipPageIfUpdated
  !insertmacro MUI_PAGE_WELCOME
!macroend
