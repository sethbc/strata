"""Device ownership and verified transfer for marked section 16 recorder takes."""
import fcntl
import hashlib
import json
import os
import re
import shlex
import uuid

from norns import RigError
from wavmeasure import JACK_PCM16_FORMAT


def _sync(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def reserve(rig, root, name, seconds, capture):
    ident = capture['id']
    if name not in ('rt-normal', 'rt-toggles', 'rm-tail') or not re.fullmatch('[0-9a-f]{32}', ident):
        raise ValueError('invalid transition recorder identity')
    stem = name + '-' + ident
    folder = root + '/' + stem
    wav = folder + '/take.wav'
    owner = folder + '/owner-' + uuid.uuid4().hex
    local_owner = stem + '-' + os.path.basename(owner) + '.verified'
    source = dict(id=ident, case=capture.get('case'), name=name, seconds=seconds,
                  target=rig.device.target, remote=wav, owner=owner, local=stem + '.wav', local_owner=local_owner)
    if name == "rm-tail":
        source.update(ports=list(capture["ports"]), unit=capture["unit"], commit=capture["commit"],
                      expected_format=JACK_PCM16_FORMAT)
    if os.path.lexists(os.path.join(rig.out, '16', stem + '-source.json')):
        raise FileExistsError('transition recorder already registered for ' + ident)
    capture['raw'] = source
    receipt = rig.save_json('16', stem + '-source', source)
    _sync(receipt)
    _sync(os.path.dirname(receipt))
    # mkdir refuses a previous owner. The second link identifies this exact inode
    # even if another file is later put at the recorder's advertised pathname.
    rig.device.ssh('umask 077 && mkdir -p -- %s && mkdir -- %s && touch -- %s && ln -- %s %s' %
                   tuple(map(shlex.quote, (root, folder, wav, wav, owner))))
    return source


def owned(source):
    wav, owner = map(shlex.quote, (source['remote'], source['owner']))
    return f'test ! -L {wav} && test ! -L {owner} && test -f {wav} && test {wav} -ef {owner}'


def with_exit_receipt(command, source):
    # The SSH client can exit before the device writer. Only its supervising
    # shell can confirm that jack_rec has stopped writing this inode.
    done = shlex.quote(source['owner'] + '.exit')
    remote = shlex.quote(source['remote'])
    return (f'{command}; status=$?; {{ echo "$status" && stat -c %s -- {remote} && sha256sum < {remote}; }} '
            f'> {done}.part && mv -- {done}.part {done}; exit "$status"')


def archive(rig, source, section):
    """Leave the device inode in place until a durable local copy matches its size and digest."""
    from rig import RIG_AUDIO

    name, ident = source['name'], source['id']
    stem = name + '-' + ident
    folder = RIG_AUDIO + '/' + stem
    if (section != '16' or name not in ('rt-normal', 'rt-toggles', 'rm-tail') or not re.fullmatch('[0-9a-f]{32}', ident)
            or source['local'] != stem + '.wav' or source['remote'] != folder + '/take.wav'
            or not re.fullmatch(re.escape(folder) + '/owner-[0-9a-f]{32}', source['owner'])):
        raise ValueError('unexpected transition recorder source')
    if source['target'] != rig.device.target:
        raise RigError('transition recording belongs to another device')
    directory = os.path.join(rig.out, section)
    with open(os.path.join(directory, stem + '-source.json'), 'rb') as registration:
        fcntl.flock(registration, fcntl.LOCK_EX)
        registered = json.load(registration)
        if (registered.get('local_owner') != stem + '-' + os.path.basename(source['owner']) + '.verified'
                or any(source.get(key) != value for key, value in registered.items())):
            raise ValueError('transition recording does not match its original registration')
        return _archive(rig, source, registered, section, stem, directory)


def _verify(path, closed):
    actual = hashlib.sha256()
    with open(path, 'rb') as wav:
        for chunk in iter(lambda: wav.read(128 * 1024), b''):
            actual.update(chunk)
        if wav.tell() != closed['size'] or actual.hexdigest() != closed['sha256']:
            raise ValueError('transition WAV differs from the closed device recording')
        os.fsync(wav.fileno())


def _confirm_close(rig, section, stem, path, expected):
    # Older interrupted writers could leave partial JSON at the final name.
    # Repair it only while the device still supplies the owned close receipt.
    if os.path.lexists(path):
        if os.path.islink(path) or not os.path.isfile(path):
            raise FileExistsError(path)
        with open(path, 'rb') as receipt:
            try:
                stored = json.load(receipt)
            except (UnicodeDecodeError, json.JSONDecodeError):
                pass
            else:
                if stored != expected:
                    raise ValueError('stored close receipt disagrees with the device')
                return
    staged = rig.evidence_path(section, stem + '-closed.part.json')
    with open(staged, 'x', encoding='utf-8') as out:
        json.dump(expected, out, sort_keys=True)
        out.flush()
        os.fsync(out.fileno())
    final = rig.evidence_path(section, stem + '-closed.json')
    os.replace(staged, final)
    with open(final, 'rb') as receipt:
        if json.load(receipt) != expected:
            raise ValueError('published close receipt disagrees with the device')


def _archive(rig, source, registered, section, stem, directory):
    remote, owner = map(shlex.quote, (source['remote'], source['owner']))
    folder = shlex.quote(os.path.dirname(source['remote']))
    done = shlex.quote(source['owner'] + '.exit')
    guard = owned(source)
    local = os.path.join(directory, source['local'])
    witness = os.path.join(directory, source['local_owner'])
    existing = os.path.lexists(local)
    pinned = os.path.lexists(witness)
    if pinned and (os.path.islink(witness) or not os.path.isfile(witness)):
        raise FileExistsError(witness)
    if existing and (os.path.islink(local) or not pinned or not os.path.samefile(local, witness)):
        raise FileExistsError(local)
    def absent(path):
        return f'test ! -e {path} && test ! -L {path}'

    unlinked = ' && '.join(absent(path) for path in (remote, owner, done, done + '.part'))
    # A failed rmdir can leave a directory after all registered links are gone.
    # It may now contain someone else's files. No retry may remove that directory.
    # Only the shell selects the first field. Bytes read from .exit always follow 'close'.
    reply = rig.device.ssh(
        f'if {absent(folder)}; then echo released; '
        f'elif test ! -L {folder} && test -d {folder} && test -x {folder}; then '
        f'if {unlinked}; then echo directory-remains; '
        f'else {guard} && test ! -L {done} && test -f {done} && echo close && cat -- {done}; fi; '
        f'else exit 1; fi').split()
    local_only = reply in (['released'], ['directory-remains'])
    closed_path = os.path.join(directory, stem + '-closed.json')
    if local_only:
        if not pinned:
            raise RigError('device source missing without a verified local recording')
        if os.path.islink(closed_path) or not os.path.isfile(closed_path):
            raise FileNotFoundError(closed_path)
        with open(closed_path, 'rb') as receipt:
            closed = json.load(receipt)
        if not isinstance(closed, dict) or any(key not in closed or closed[key] != value
                                                for key, value in registered.items()):
            raise ValueError('close receipt belongs to another recording')
        if (type(closed.get('returncode')) is not int or closed['returncode'] < 0
                or type(closed.get('size')) is not int or not isinstance(closed.get('sha256'), str)):
            raise ValueError('invalid stored recorder close receipt')
    else:
        if (len(reply) != 5 or reply[0] != 'close' or not reply[1].isdigit() or not reply[2].isdigit()
                or not re.fullmatch('[0-9a-f]{64}', reply[3]) or reply[4] != '-'):
            raise RigError('could not fingerprint the owned transition recording')
        closed = dict(registered, returncode=int(reply[1]), size=int(reply[2]), sha256=reply[3])
        _confirm_close(rig, section, stem, closed_path, closed)
        if not pinned:
            partial = rig.evidence_path(section, stem + '.part')
            rig.device.fetch(source['remote'], partial)
            _verify(partial, closed)
            witness = rig.evidence_path(section, source['local_owner'])
            os.link(partial, witness)
            os.unlink(partial)
    # This original-inode witness survives a crash on either side of the final
    # link. A byte-identical replacement never authorizes releasing the device.
    _verify(witness, closed)
    if not existing:
        local = rig.evidence_path(section, source['local'])
        os.link(witness, local)
    _sync(closed_path)
    _sync(directory)
    source.update(returncode=closed['returncode'], size=closed['size'], sha256=closed['sha256'], transferred=True)
    if not local_only:
        digest = closed['sha256']
        rig.device.ssh(f'{guard} && test "$(sha256sum < {remote})" = "{digest}  -" && '
                       f'rm -- {remote} {owner} {done} && rmdir -- {folder}')
    if reply == ['directory-remains']:
        source['release_directory_remaining'] = True
    else:
        source.pop('release_directory_remaining', None)
    return local
