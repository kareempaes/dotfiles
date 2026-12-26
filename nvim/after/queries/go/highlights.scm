; extends

; Declaration keywords in the theme's blue (@keyword.function), as in classic Monokai; the
; rest stay pink. Priority 126 because gopls' semantic tokens (125) paint every keyword
; as @keyword, which is also why a plain "func" was pink.
([
  "func"
  "type"
  "struct"
  "interface"
  "var"
  "const"
] @keyword.function
  (#set! priority 126))
