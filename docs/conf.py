# Configuration file for the Sphinx documentation builder.
#
# For the full list of built-in configuration values, see the documentation:
# https://www.sphinx-doc.org/en/master/usage/configuration.html

import json
import os
import re
import sys

# -- Project information -----------------------------------------------------
# https://www.sphinx-doc.org/en/master/usage/configuration.html#project-information

project = 'Bialet'
copyright = '2026, Rodrigo "Albo" Arce'
author = 'Rodrigo "Albo" Arce'


def _get_bialet_version():
    header = os.path.join(os.path.dirname(__file__), '..', 'src', 'bialet.h')
    with open(header) as f:
        for line in f:
            m = re.match(r'#define\s+BIALET_VERSION\s+"([^"]+)"', line)
            if m:
                return m.group(1)
    return '0.0.0'


def _get_release_date():
    """Date of the newest CHANGELOG entry, rendered as `10 Nov 2026`.

    The changelog heading is where a release date is written down, so reading
    it here keeps the landing-page stamp from drifting away from the file."""
    months = ('Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
              'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec')
    path = os.path.join(os.path.dirname(__file__), '..', 'CHANGELOG.md')
    try:
        with open(path, encoding='utf-8') as f:
            for line in f:
                m = re.match(r'##\s+\S+\s+[-\u2014]\s+(\d{4})-(\d{2})-(\d{2})', line)
                if m:
                    year, month, day = m.groups()
                    return f'{int(day)} {months[int(month) - 1]} {year}'
    except OSError:
        pass
    return ''


_bialet_version = _get_bialet_version()
_release_date = _get_release_date()
version = _bialet_version
_release_tag = f'v{_bialet_version}'
_release_base = f'https://github.com/bialet/bialet/releases/download/{_release_tag}'
_release_urls = {
    'linux_arm64': f'{_release_base}/bialet-{_release_tag}-linux-arm64.tar.gz',
    'linux_x64': f'{_release_base}/bialet-{_release_tag}-linux-x86_64.tar.gz',
    'linux_x64_musl':
        f'{_release_base}/bialet-{_release_tag}-linux-x86_64-musl.tar.gz',
    'macos_arm64': f'{_release_base}/bialet-{_release_tag}-macos-arm64.tar.gz',
    'windows': f'{_release_base}/bialet-{_release_tag}-windows-x86_64.zip',
}

_release_stamp = f'v{_bialet_version}'

_substitutions = {
    'bialet_version': _bialet_version,
    'release_stamp': _release_stamp,
    'release_tag': _release_tag,
    'release_base_url': _release_base,
    'release_linux_arm64_url': _release_urls['linux_arm64'],
    'release_linux_x64_url': _release_urls['linux_x64'],
    'release_linux_x64_musl_url': _release_urls['linux_x64_musl'],
    'release_macos_arm64_url': _release_urls['macos_arm64'],
    'release_windows_url': _release_urls['windows'],
}


def _replace_placeholders(app, docname, source):
    for key, value in _substitutions.items():
        source[0] = source[0].replace('{{' + key + '}}', value)


def _generate_ai_prompt_js(app):
    """Build _static/ai-prompt.js from the prompt files so the AI prompt page's
    "Copy" buttons can copy them without duplicating the text."""
    here = os.path.dirname(__file__)
    parts = {}
    for key, name in (('core', 'prompt-guide.md'),
                      ('reference', 'prompt-reference.md')):
        with open(os.path.join(here, name), encoding='utf-8') as f:
            parts[key] = f.read()
    dest_dir = os.path.join(here, '_static')
    os.makedirs(dest_dir, exist_ok=True)
    with open(os.path.join(dest_dir, 'ai-prompt.js'), 'w', encoding='utf-8') as f:
        f.write('// Auto-generated from the prompt files during the docs build. '
                'Do not edit directly.\n')
        f.write('window.BIALET_AI_PROMPT = '
                + json.dumps(parts['core']) + ';\n')
        f.write('window.BIALET_AI_PROMPT_FULL = '
                + json.dumps(parts['core'] + '\n\n' + parts['reference']) + ';\n')


def setup(app):
    # The stock Pygments Wren lexer does not know Bialet's SQL backticks or
    # inline HTML, so it paints both as errors. Use the project lexer for
    # `wren` code blocks and literalinclude.
    sys.path.insert(0, os.path.dirname(__file__))
    from lexer import BialetLexer

    app.add_lexer('wren', BialetLexer)

    app.connect('source-read', _replace_placeholders)
    app.connect('builder-inited', _generate_ai_prompt_js)

# -- General configuration ---------------------------------------------------
# https://www.sphinx-doc.org/en/master/usage/configuration.html#general-configuration

extensions = [
    'myst_parser',
    'sphinx_design',
    'sphinxext.opengraph',
    'sphinx_copybutton',
    'sphinx_llms_txt',
    'notfound.extension',
]

# Let MyST register GitHub-style heading anchors (e.g. #postname for
# "### post(name)") so intra-page links work without explicit labels.
myst_heading_anchors = 3

templates_path = ['_templates']
exclude_patterns = ['requirements.txt', 'prompt-guide.md', 'prompt-reference.md', 'examples/example.md']

highlight_language = 'wren'
highlight_options = {'guess_lang': False}

suppress_warnings = ['misc.highlighting_failure']

# -- Options for sphinx-llms-txt ----------------------------------------------
# https://sphinx-llms-txt.readthedocs.io/en/latest/configuration-values.html

llms_txt_title = 'Bialet'
llms_txt_summary = (
    'A single-binary web framework: an HTTP server, SQLite, and the Wren '
    'scripting language in one executable. File-based routing, no build step. '
    'Single-threaded; deploy behind a reverse proxy.'
)
llms_txt_exclude = ['getting-started']


# -- Options for HTML output -------------------------------------------------
# https://www.sphinx-doc.org/en/master/usage/configuration.html#options-for-html-output

html_theme = 'sphinx_book_theme'
html_static_path = ['_static']
html_css_files = ["custom.css"]
html_js_files = [
    ("ai-prompt.js", {"defer": "defer"}),
    ("copy.js", {"defer": "defer"}),
]
html_favicon = '../src/favicon.ico'
html_title = 'Bialet'
html_theme_options = {
    "logo": {
        "text": "Bialet Documentation",
        "image_light": "_static/logo.png",
        "image_dark": "_static/logo.png",
    },
    "repository_url": "https://github.com/bialet/bialet",
    "path_to_docs": "docs",
    "use_edit_page_button": True,
    "use_repository_button": True,
    "use_issues_button": True,
}
# The theme reads the starting colour mode from the template context, not from
# html_theme_options (which warns about an unknown key).
html_context = {"default_mode": "auto"}

html_show_copyright = False
html_show_sphinx = False

ogp_site_url = "https://bialet.dev/"
ogp_image = "https://bialet.dev/_static/og-image.png"

# The 404 page is served from any URL depth, so its asset links must be
# absolute. notfound.extension generates 404.html; the prefix is the site root.
notfound_urls_prefix = "/"
notfound_page_title = "Page not found"

source_suffix = {
    '.rst': 'restructuredtext',
    '.txt': 'markdown',
    '.md': 'markdown',
}
