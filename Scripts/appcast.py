#!/usr/bin/env python3
"""Write a one-item Sparkle appcast for a GitHub release.

The feed is uploaded as a release asset, and the app reads it from
https://github.com/OWNER/REPO/releases/latest/download/appcast.xml, so it only ever needs the newest
release. Release notes (GitHub's Markdown) become simple HTML for Sparkle's update window.
"""
import argparse, html, re
from email.utils import formatdate

def inline(text):
    text = html.escape(text, quote=False)
    text = re.sub(r"\[([^\]]+)\]\((https?://[^)\s]+)\)", r'<a href="\2">\1</a>', text)
    text = re.sub(r"(?<![\"'>=])(https?://[^\s<]+)", r'<a href="\1">\1</a>', text)
    text = re.sub(r"\*\*([^*]+)\*\*", r"<b>\1</b>", text)
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
    return text

def markdown_to_html(md):
    out, in_list = [], False
    for raw in md.splitlines():
        line = raw.strip()
        bullet = re.match(r"^[-*+]\s+(.*)", line)
        if bullet:
            if not in_list:
                out.append("<ul>"); in_list = True
            out.append("<li>%s</li>" % inline(bullet.group(1)))
            continue
        if in_list:
            out.append("</ul>"); in_list = False
        if not line or line.startswith("<!--"):
            continue
        heading = re.match(r"^#{1,6}\s+(.*)", line)
        out.append("<h3>%s</h3>" % inline(heading.group(1)) if heading else "<p>%s</p>" % inline(line))
    if in_list:
        out.append("</ul>")
    return "\n".join(out)

def main():
    ap = argparse.ArgumentParser()
    for flag in ("repo", "tag", "version", "build", "min-os", "signature"):
        ap.add_argument("--" + flag, required=True)
    ap.add_argument("--notes", help="Markdown file with the release notes")
    ap.add_argument("--download-url", help="Where the zip is (default: this release's Cohort.zip on GitHub)")
    a = ap.parse_args()

    sig = re.search(r'sparkle:edSignature="([^"]+)"', a.signature)
    length = re.search(r'length="(\d+)"', a.signature)
    if not sig or not length:
        raise SystemExit("unexpected sign_update output: %r" % a.signature)

    page = "https://github.com/%s/releases/tag/%s" % (a.repo, a.tag)
    notes = open(a.notes, encoding="utf-8").read() if a.notes else ""
    body = markdown_to_html(notes) or "<p>See the release notes on GitHub.</p>"
    print("""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Cohort</title>
    <link>https://github.com/{repo}</link>
    <description>Updates for Cohort.</description>
    <language>en</language>
    <item>
      <title>Cohort {version}</title>
      <link>{page}</link>
      <pubDate>{date}</pubDate>
      <sparkle:version>{build}</sparkle:version>
      <sparkle:shortVersionString>{version}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{min_os}</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>{page}</sparkle:fullReleaseNotesLink>
      <description><![CDATA[{body}]]></description>
      <enclosure url="{download}"
                 type="application/octet-stream"
                 sparkle:edSignature="{sig}"
                 length="{length}" />
    </item>
  </channel>
</rss>""".format(repo=a.repo, version=html.escape(a.version), page=page, date=formatdate(usegmt=True),
                 build=a.build, min_os=a.min_os,
                 download=html.escape(a.download_url or "https://github.com/%s/releases/download/%s/Cohort.zip" % (a.repo, a.tag)), body=body.replace("]]>", "]]&gt;"), tag=a.tag,
                 sig=sig.group(1), length=length.group(1)))

if __name__ == "__main__":
    main()
