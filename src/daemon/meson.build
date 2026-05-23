# reary-daemon — JSON-RPC over stdio, links against libgeary-engine.
# Frontend (Electron) talks to this binary as a child process.

daemon_sources = files(
  'daemon-main.vala',
  'daemon-methods.vala',
  'daemon-methods-ext.vala',
  'daemon-rpc.vala',
  'daemon-config.vala',
  'daemon-credentials.vala',
  'daemon-secret.vala',
  'daemon-state.vala',
)

gio_unix = dependency('gio-unix-2.0')
libsecret_dep = dependency('libsecret-1')

daemon_dependencies = [
  config_dep,
  engine_dep,
  gee,
  gio,
  gio_unix,
  glib,
  gmime,
  json_glib,
  libsecret_dep,
]

executable('reary-daemon',
  daemon_sources,
  dependencies: daemon_dependencies,
  vala_args: geary_vala_args,
  c_args: geary_c_args,
  install: true,
)
