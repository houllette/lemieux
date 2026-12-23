[
  calls: [
    forbidden: [
      {"*", ["System.halt", "System.stop", ":erlang.halt"], except: ["Lemieux.CLI"]},
      {"*", ["Lmx.*"]}
    ]
  ]
]
