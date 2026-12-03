"""Editable PDF/EPUB contents with verified targets and recoverable original files."""
from __future__ import annotations

import fcntl
import hashlib
import io
import json
import os
import posixpath
import shutil
import tempfile
from pathlib import Path
from urllib.parse import unquote, urlsplit
from uuid import UUID
from xml.etree import ElementTree as ET
from zipfile import ZipFile, ZIP_STORED

from PIL import Image
from pypdf import PdfReader, PdfWriter


class ContentsConflict(ValueError):
    pass


def digest(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def versions(files):
    return {fmt: digest(path) for fmt, path in files.items()}


def member(base, reference):
    url = urlsplit(reference)
    if url.scheme or url.netloc or url.query or not url.path:
        raise ValueError('invalid_epub_target')
    name = posixpath.normpath(posixpath.join(posixpath.dirname(base), unquote(url.path)))
    if name.startswith(('/', '../')) or name == '..' or '\\' in name:
        raise ValueError('invalid_epub_target')
    return name


def read_member(archive, name, limit=8_000_000):
    info = archive.getinfo(name)
    if info.file_size > limit:
        raise ValueError('epub_resource_too_large')
    return archive.read(info)


def pdf_entries(reader):
    entries = []
    def visit(nodes, depth=0):
        for node in nodes:
            if isinstance(node, list):
                visit(node, depth+1)
            else:
                page = reader.get_destination_page_number(node)
                # Broken source destinations never become invented page numbers.
                if page is not None and 0 <= page < len(reader.pages):
                    entries.append(dict(title=str(node.title), depth=min(depth, 8), page=page+1))
        if len(entries) > 1000:
            raise ValueError('too_many_contents_entries')
    visit(reader.outline)
    return entries


def epub_structure(path):
    """Read the real OPF spine and assign stable anchors to image-only scanned pages."""
    with ZipFile(path) as archive:
        container = ET.fromstring(read_member(archive, 'META-INF/container.xml'))
        opf = container.find('.//{*}rootfile').attrib['full-path']
        if opf not in archive.namelist() or opf.startswith('/') or '..' in opf.split('/'):
            raise ValueError('invalid_epub_package')
        package = ET.fromstring(read_member(archive, opf))
        manifest = {item.get('id'): item for item in package.findall('{*}manifest/{*}item')}
        targets, documents, images = [], {}, []
        for ref in package.findall('{*}spine/{*}itemref'):
            item = manifest.get(ref.get('idref'))
            if item is None or item.get('media-type') not in ('application/xhtml+xml', 'text/html'):
                continue
            name = member(opf, item.get('href', ''))
            document = ET.fromstring(read_member(archive, name))
            documents[name] = document
            title = document.findtext('.//{*}title') or f'章节 {len(documents)}'
            targets.append(dict(key=name, label=title))
            for element in document.iter():
                tag = element.tag.rsplit('}', 1)[-1]
                if tag == 'img':
                    number = len(images)+1
                    identifier = element.get('id') or f'cwa-contents-image-{number}'
                    # Do not collide with an author's existing element ID.
                    if not element.get('id') and any(e.get('id') == identifier for e in document.iter()):
                        raise ValueError('epub_anchor_collision')
                    element.set('id', identifier)
                    target = dict(key=name+'#'+identifier, label=f'图片页 {number}')
                    targets.append(target)
                    images.append(dict(target=target['key'], source=member(name, element.get('src', ''))))
                elif tag in ('h1', 'h2', 'h3', 'h4') and element.get('id'):
                    targets.append(dict(key=name+'#'+element.get('id'), label=''.join(element.itertext())[:150] or title))
                if len(targets) > 3000:
                    raise ValueError('too_many_epub_targets')
        return opf, package, documents, targets, images


def image_signature(data):
    with Image.open(io.BytesIO(data)) as image:
        if image.width*image.height > 40_000_000:
            raise ValueError('page_image_too_large')
        image = image.convert('L').resize((17, 16))
        pixels = list(image.getdata())
    value = 0
    for row in range(16):
        for col in range(16):
            value = (value << 1) | int(pixels[row*17+col] > pixels[row*17+col+1])
    return value


def preview(files):
    before = versions(files)
    reader = PdfReader(files['PDF']) if 'PDF' in files else None
    if reader is not None and reader.is_encrypted:
        raise ValueError('encrypted_pdf')
    entries = pdf_entries(reader) if reader else []
    targets = []
    if 'EPUB' in files:
        _, _, _, targets, images = epub_structure(files['EPUB'])
        with ZipFile(files['EPUB']) as archive:
            signatures = [(image_signature(read_member(archive, image['source'], 20_000_000)), image['target']) for image in images]
        for entry in entries:
            entry['epub'] = ''
            try:
                page_images = reader.pages[entry['page']-1].images
                if not page_images or len(signatures) < 2:
                    continue
                signature = image_signature(page_images[0].data)
                candidates = sorted(((signature ^ value).bit_count(), key) for value, key in signatures)
                # Automatic matches need both low distance and a clear margin.
                if candidates[0][0] <= 20 and candidates[1][0]-candidates[0][0] >= 10:
                    entry['epub'] = candidates[0][1]
            except (ValueError, KeyError, OSError):
                pass
    if before != versions(files):
        raise ContentsConflict('files_changed')
    return dict(versions=before, entries=entries, page_count=len(reader.pages) if reader else 0,
                epub_targets=targets, formats=list(files))


def validate_entries(entries, files, page_count, targets):
    if not isinstance(entries, list) or not 1 <= len(entries) <= 1000:
        raise ValueError('invalid_contents_entries')
    keys = {item['key'] for item in targets}
    result = []
    previous = 0
    for index, entry in enumerate(entries):
        if not isinstance(entry, dict) or set(entry)-{'title', 'depth', 'page', 'epub'}:
            raise ValueError('invalid_contents_entry')
        title, depth = entry.get('title'), entry.get('depth')
        if not isinstance(title, str) or not 1 <= len(title.strip()) <= 200 or any(ord(c) < 32 for c in title):
            raise ValueError('invalid_contents_title')
        if type(depth) is not int or not 0 <= depth <= 8 or (index == 0 and depth != 0) or depth > previous+1:
            raise ValueError('invalid_contents_depth')
        value = dict(title=title.strip(), depth=depth)
        if 'PDF' in files:
            page = entry.get('page')
            if type(page) is not int or not 1 <= page <= page_count:
                raise ValueError('invalid_pdf_page')
            value['page'] = page
        if 'EPUB' in files:
            if entry.get('epub') not in keys:
                raise ValueError('epub_target_required')
            value['epub'] = entry['epub']
        result.append(value)
        previous = depth
    return result


def write_pdf(source, target, entries):
    reader = PdfReader(source)
    writer = PdfWriter(clone_from=reader)
    if '/Outlines' in writer.root_object:
        del writer.root_object['/Outlines']
    parents = []
    for entry in entries:
        depth = entry['depth']
        parent = parents[depth-1] if depth else None
        node = writer.add_outline_item(entry['title'], entry['page']-1, parent=parent)
        parents = parents[:depth]+[node]
    with Path(target).open('wb') as stream:
        writer.write(stream)
    if pdf_entries(PdfReader(target)) != [{k: e[k] for k in ('title', 'depth', 'page')} for e in entries]:
        raise ValueError('pdf_contents_verification_failed')


def write_epub(source, target, entries):
    opf, package, documents, _, _ = epub_structure(source)
    manifest = package.find('{*}manifest')
    spine = package.find('{*}spine')
    ncx_items = [item for item in manifest if item.get('media-type') == 'application/x-dtbncx+xml']
    if ncx_items:
        ncx_item = ncx_items[0]
        ncx_name = member(opf, ncx_item.get('href'))
    else:
        identifier = 'cwa-contents-ncx'
        if any(item.get('id') == identifier for item in manifest):
            raise ValueError('epub_manifest_collision')
        ncx_name = posixpath.join(posixpath.dirname(opf), 'cwa-contents.ncx')
        ncx_item = ET.SubElement(manifest, '{http://www.idpf.org/2007/opf}item', {'id': identifier, 'href': 'cwa-contents.ncx', 'media-type': 'application/x-dtbncx+xml'})
    spine.set('toc', ncx_item.get('id'))
    ns = 'http://www.daisy.org/z3986/2005/ncx/'
    ncx = ET.Element('ncx', {'xmlns': ns, 'version': '2005-1'})
    head = ET.SubElement(ncx, 'head')
    uid = package.findtext('.//{http://purl.org/dc/elements/1.1/}identifier') or 'cwa-contents'
    for name, content in [('dtb:uid', uid), ('dtb:depth', str(max(e['depth'] for e in entries)+1)), ('dtb:totalPageCount', '0'), ('dtb:maxPageNumber', '0')]:
        ET.SubElement(head, 'meta', {'name': name, 'content': content})
    ET.SubElement(ET.SubElement(ncx, 'docTitle'), 'text').text = package.findtext('.//{http://purl.org/dc/elements/1.1/}title') or '目录'
    navmap = ET.SubElement(ncx, 'navMap')
    parents = []
    for index, entry in enumerate(entries):
        depth = entry['depth']
        node = ET.SubElement(parents[depth-1] if depth else navmap, 'navPoint', {'id': f'cwa-section-{index}', 'playOrder': str(index+1)})
        ET.SubElement(ET.SubElement(node, 'navLabel'), 'text').text = entry['title']
        ET.SubElement(node, 'content', {'src': posixpath.relpath(entry['epub'].split('#')[0], posixpath.dirname(ncx_name) or '.') + ('#'+entry['epub'].split('#', 1)[1] if '#' in entry['epub'] else '')})
        parents = parents[:depth]+[node]
    replacements = {name: ET.tostring(document, encoding='utf-8', xml_declaration=True) for name, document in documents.items()}
    replacements[opf] = ET.tostring(package, encoding='utf-8', xml_declaration=True)
    replacements[ncx_name] = ET.tostring(ncx, encoding='utf-8', xml_declaration=True)
    # EPUB 3 readers prefer the navigation document over NCX; update both.
    for item in manifest:
        if 'nav' not in item.get('properties', '').split():
            continue
        name = member(opf, item.get('href'))
        if name in documents:
            doc = documents[name]
        else:
            with ZipFile(source) as archive:
                doc = ET.fromstring(read_member(archive, name))
        toc = next((node for node in doc.iter() if node.tag.rsplit('}', 1)[-1] == 'nav' and 'toc' in node.get('{http://www.idpf.org/2007/ops}type', '').split()), None)
        if toc is None:
            body = doc.find('{*}body')
            if body is None:
                raise ValueError('invalid_epub_navigation')
            toc = ET.SubElement(body, '{http://www.w3.org/1999/xhtml}nav', {'{http://www.idpf.org/2007/ops}type': 'toc'})
        for child in list(toc):
            toc.remove(child)
        lists = [ET.SubElement(toc, '{http://www.w3.org/1999/xhtml}ol')]
        last = None
        for entry in entries:
            depth = entry['depth']
            while len(lists) <= depth:
                lists.append(ET.SubElement(last, '{http://www.w3.org/1999/xhtml}ol'))
            lists = lists[:depth+1]
            last = ET.SubElement(lists[depth], '{http://www.w3.org/1999/xhtml}li')
            file, _, anchor = entry['epub'].partition('#')
            ET.SubElement(last, '{http://www.w3.org/1999/xhtml}a', {'href': posixpath.relpath(file, posixpath.dirname(name) or '.') + ('#'+anchor if anchor else '')}).text = entry['title']
        replacements[name] = ET.tostring(doc, encoding='utf-8', xml_declaration=True)
    with ZipFile(source) as original, ZipFile(target, 'w') as output:
        output.writestr('mimetype', b'application/epub+zip', compress_type=ZIP_STORED)
        for item in original.infolist():
            if item.filename == 'mimetype':
                continue
            output.writestr(item, replacements.pop(item.filename, None) if item.filename in replacements else original.read(item))
        for name, data in replacements.items():
            output.writestr(name, data)
    verify_epub(target, entries)


def verify_epub(path, entries):
    with ZipFile(path) as archive:
        for entry in entries:
            name, _, anchor = entry['epub'].partition('#')
            doc = ET.fromstring(read_member(archive, name))
            if anchor and not any(node.get('id') == anchor for node in doc.iter()):
                raise ValueError('epub_contents_verification_failed')
        opf, package, _, _, _ = epub_structure(path)
        item = next(item for item in package.findall('{*}manifest/{*}item') if item.get('id') == package.find('{*}spine').get('toc'))
        nodes = ET.fromstring(read_member(archive, member(opf, item.get('href')))).findall('.//{*}navPoint')
        if [node.findtext('{*}navLabel/{*}text') for node in nodes] != [entry['title'] for entry in entries]:
            raise ValueError('epub_contents_verification_failed')


def publish(files, payload, backup_root):
    """Stage every output, retain verified originals, then replace with rollback on failure."""
    operation = str(UUID(payload.get('operation_id', '')))
    root = Path(backup_root)
    root.mkdir(parents=True, exist_ok=True)
    with (root/'contents.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        operation_dir = root/operation
        manifest_path = operation_dir/'operation.json'
        intent = hashlib.sha256(json.dumps(payload, sort_keys=True).encode()).hexdigest()
        if manifest_path.exists():
            record = json.loads(manifest_path.read_text())
            if record['intent'] != intent:
                raise ContentsConflict('operation_reused')
            if record['state'] == 'completed':
                return record['result']
            raise ContentsConflict('operation_needs_recovery')
        if versions(files) != payload.get('versions'):
            raise ContentsConflict('files_changed')
        reader = PdfReader(files['PDF']) if 'PDF' in files else None
        targets = epub_structure(files['EPUB'])[3] if 'EPUB' in files else []
        entries = validate_entries(payload.get('entries'), files, len(reader.pages) if reader else 0, targets)
        operation_dir.mkdir(exist_ok=True)
        record = dict(intent=intent, state='preparing', sources={fmt:str(path) for fmt,path in files.items()},
                      originals=payload['versions'], replacements={})
        def journal():
            temporary = manifest_path.with_suffix('.tmp')
            temporary.write_text(json.dumps(record, ensure_ascii=False))
            os.replace(temporary, manifest_path)
        journal()
        stages, changed = {}, []
        try:
            for fmt, source in files.items():
                source = Path(source)
                if fmt == 'PDF' and pdf_entries(reader) == [{key: entry[key] for key in ('title','depth','page')} for entry in entries]:
                    continue
                backup = operation_dir/('original.'+fmt.lower())
                shutil.copy2(source, backup)
                if digest(backup) != payload['versions'][fmt]:
                    raise ContentsConflict('files_changed')
                descriptor, name = tempfile.mkstemp(prefix='.cwa-contents-', suffix='.'+fmt.lower(), dir=source.parent)
                os.close(descriptor)
                stages[fmt] = Path(name)
                (write_pdf if fmt == 'PDF' else write_epub)(source, stages[fmt], entries)
                shutil.copymode(source, stages[fmt])
                with stages[fmt].open('rb') as stream:
                    os.fsync(stream.fileno())
                record['replacements'][fmt] = digest(stages[fmt])
            if versions(files) != payload['versions']:
                raise ContentsConflict('files_changed')
            record['state'] = 'prepared'
            journal()
            for fmt, stage in stages.items():
                os.replace(stage, files[fmt])
                changed.append(fmt)
            result = dict(operation_id=operation, entries=len(entries), formats=list(files),
                          changed=changed, versions=versions(files), backup_id=operation,
                          sizes={fmt: Path(path).stat().st_size for fmt,path in files.items()})
            record.update(state='completed', result=result)
            journal()
            return result
        except Exception:
            for fmt in reversed(changed):
                if digest(files[fmt]) == record['replacements'][fmt]:
                    restore = Path(str(files[fmt])+'.contents-restore')
                    shutil.copy2(operation_dir/('original.'+fmt.lower()), restore)
                    os.replace(restore, files[fmt])
            record['state'] = 'failed'
            journal()
            raise
        finally:
            for stage in stages.values():
                stage.unlink(missing_ok=True)
