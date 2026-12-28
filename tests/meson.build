# Built only for `meson test`: the schema the indicator installs, compiled where the test can read it
schema = custom_target(
    'test-schemas',
    input: meson.project_source_root() / 'data' / 'keyboard.gschema.xml',
    output: 'gschemas.compiled',
    command: [
        find_program('glib-compile-schemas'),
        '--targetdir=@OUTDIR@',
        meson.project_source_root() / 'data',
    ],
    build_by_default: false,
)

src = meson.project_source_root() / 'src'

test(
    'indicator',
    executable(
        'test-indicator',
        'IndicatorTest.vala',
        'Stall.vala',
        src / 'DesktopIntegration.vala',
        src / 'Indicator.vala',
        src / 'LayoutButton.vala',
        src / 'PopoverWidget.vala',
        src / 'XkbRegistry.vala',
        gresource,
        config_file,
        dependencies: indicator_deps + [dependency('gio-unix-2.0')],
        build_by_default: false,
    ),
    env: [
        'GSETTINGS_BACKEND=memory',
        'GSETTINGS_SCHEMA_DIR=' + meson.current_build_dir(),
        'XKB_CONFIG_ROOT=' + meson.current_source_dir() / 'xkb',
    ],
    depends: schema,
    timeout: 60,
)
