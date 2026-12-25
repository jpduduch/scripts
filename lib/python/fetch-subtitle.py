#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = [
#     "subliminal>=2.3",
#     "ffsubsync>=0.4.29",
#     "pysubs2>=1.7",
# ]
# ///
"""Finds a subtitle for a movie online and syncs it to the movie's audio.

1. Checks the movie: it must have an audio track (ffsubsync listens to it).
   Lists embedded subtitle tracks and any subtitle file already next to it.
2. Identifies the movie (file hash, name, IMDb/TMDb metadata) and searches the
   subliminal providers (OpenSubtitles.com, Podnapisi, Gestdown, ...).
   Candidates are ranked by subliminal's score; a hash match means the
   subtitle was made for this exact file.
   For videos found inside a folder argument, the names of the folders, from
   that folder down, are searched too ("Star Wars/A New Hope.mkv" is also
   searched as "Star Wars A New Hope"). Sites may number a series' seasons
   differently, so a subtitle is also checked by episode title against the
   other episodes in the folder: one made for another episode is not used,
   and a doubtful one is saved beside the video, never embedded.
   With --partial-match, a subtitle whose title is too different from the
   video's is doubtful too, and videos with only doubtful ones wait: once the
   others are done, their candidates are listed for the user to choose from.
   With --subs-folder NAME, subtitle files in a folder of that name near the
   video are used first, and only a language missing there is searched online.
3. Downloads the best candidate and runs ffsubsync on it. The reference is
   the timing of the movie's own image subtitles (Blu-ray PGS) when it has
   any, since those match this exact cut and framerate; otherwise the audio.
   - offset below --tolerance and no framerate change: already in sync,
     saved untouched;
   - otherwise the corrected version is saved;
   - it cannot be aligned: the next candidate is tried (--tries).
   Against audio, the lines are matched with the moments voices start; only
   when that is unclear does ffsubsync's speech detection decide.

4. Embeds the subtitles into the movie as selectable tracks (MKV with
   mkvmerge, MP4/M4V/MOV with ffmpeg). Nothing is re-encoded. The new file is
   written next to the movie, checked (duration, track count, size) and only
   then swapped in; on any failure the original is left untouched and the
   subtitle stays beside it as <movie>.<lang>.srt.
   With --no-embed, only <movie>.<lang>.srt is written, which Jellyfin, Plex,
   Kodi and VLC also pick up automatically.

OpenSubtitles.com (by far the biggest source) needs a free account to
download. Credentials come from OPENSUBTITLES_USERNAME/OPENSUBTITLES_PASSWORD,
or from ~/.config/fetch-subtitle/opensubtitles.conf (chmod 600):

    username = me
    password = secret
"""

from __future__ import annotations

import argparse
import copy
import difflib
import functools
import json
import logging
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unicodedata
import wave
from dataclasses import dataclass, field
from datetime import timedelta
from pathlib import Path

import numpy as np
import pysubs2
from babelfish import COUNTRIES, Language, LanguageConvertError, LanguageReverseError
from guessit import guessit
from subliminal import (
    ProviderPool,
    compute_score,
    refine,
    region,
    scan_video,
)
from subliminal.exceptions import GuessingError
from subliminal.score import get_scores
from subliminal.subtitle import Subtitle
from subliminal.utils import sanitize
from subliminal.video import Episode, Video

DEFAULT_LANGUAGE = "pt-BR"
# --partial-match 0: how alike the titles must be to not ask.
DEFAULT_PARTIAL_MATCH = 0.8
# Largest shift, in seconds, still taken as in sync: about what measuring
# against the voices can tell apart.
TOLERANCE = 0.25
# Subtitles appear a little before the voice; measured on well-timed ones.
LEAD_IN = 0.2
# Clearness (see lag) from which a measurement is believed. On 19 well-timed
# subtitles it was 2.1 to 8.1 where the voices could be told apart at all; on
# 150 of another episode, 1.6 at most.
CLEAR = 2.0
# The same when looking up to 60 s away, where chance has more to pick from:
# 2.7 at least for the right ones, 2.1 at most for the others.
CLEAR_FAR = 2.5
# Speeds a subtitle made for another framerate runs at: 23.976, 24 and 25 fps.
SPEEDS = [1.0, 1.001, 1 / 1.001, 25 / 24, 24 / 25, 25 / 23.976, 23.976 / 25]
# Candidates listed per question; "a" lists them all.
LISTED = 8
# Providers that serve movies. Left out: the legacy XML-RPC OpenSubtitles API
# (shut down), and addic7ed/gestdown/tvsubtitles/subtitulamos (TV only).
DEFAULT_PROVIDERS = ["opensubtitlescom", "podnapisi", "bsplayer"]
# omdb needs an API key and tvdb is TV only; hash + guessit + TMDb are enough.
REFINERS = ["hash", "metadata", "tmdb"]
CREDENTIALS_FILE = (Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config"))
                    / "fetch-subtitle" / "opensubtitles.conf")
MKV_EXTS = {".mkv"}
# Track-name ending of the stand-in text subtitles dvd-to-mkv.sh reads with
# OCR; a fetched subtitle in the same language replaces them.
OCR_SUFFIX = "(OCR)"
FFMPEG_EXTS = {".mp4", ".m4v", ".mov"}  # subtitles go in as mov_text
# What a folder argument is searched for. Formats that cannot be embedded into
# get <movie>.<lang>.srt beside them, as when named directly.
VIDEO_EXTS = MKV_EXTS | FFMPEG_EXTS | {".avi", ".wmv", ".mpg", ".mpeg", ".ts", ".m2ts",
                                       ".webm", ".flv", ".ogv"}
# Folder names that say nothing about what is inside, left out of the search.
GENERIC_FOLDER = re.compile(
    r"(my )?(movies?|films?|filmes?|v[ií]deos?|(tv )?(shows?|series)|s[ée]ries?|tv|anime|media|"
    r"downloads?|temp|tmp|complete|extras?|bdmv|stream|video_ts|_?(assistid[ao]s?|vist[ao]s?|watched)|"
    r"(season|temporada|s|dis[ck]|disco|dvd|cd|bd|vol(ume)?)[ ._-]*\d+)", re.IGNORECASE)
# File names a disc or a ripper gives, which do not name the movie.
GENERIC_FILE = re.compile(r"movie|film|filme|video|main|feature|(title|vts)?[ ._-]*t?\d+([ ._-]\d+)*",
                          re.IGNORECASE)
# Room left over after writing a copy of the movie.
SPACE_MARGIN = 512 * 1024 * 1024
CACHE_FILE = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "subliminal" / "cache.dbm"


def eprint(*args, **kwargs):
    print(*args, file=sys.stderr, **kwargs)


class Fail(Exception):
    pass


# ---------------------------------------------------------------- 1. the movie

def probe(movie: Path) -> dict:
    """ffprobe the file; return its audio and subtitle streams."""
    try:
        out = subprocess.run(
            ["ffprobe", "-v", "error", "-print_format", "json",
             "-show_streams", "-show_format", str(movie)],
            check=True, capture_output=True, text=True,
        ).stdout
    except subprocess.CalledProcessError as exc:
        raise Fail(f"ffprobe cannot read {movie.name}: {exc.stderr.strip()}") from exc
    info = json.loads(out)
    streams = info.get("streams", [])
    return {
        "video": [s for s in streams if s.get("codec_type") == "video"],
        "audio": [s for s in streams if s.get("codec_type") == "audio"],
        "subs": [s for s in streams if s.get("codec_type") == "subtitle"],
        "duration": float(info.get("format", {}).get("duration") or 0),
    }


def check_movie(movie: Path, languages: list[Language]) -> set[str]:
    """Print what the movie has; return the alpha3 codes of its embedded subtitles."""
    info = probe(movie)
    if not info["audio"]:
        raise Fail(f"{movie.name} has no audio track, so there is nothing to sync against.")

    embedded: set[str] = set()
    mins = int(info["duration"] // 60)
    eprint(f"  {len(info['audio'])} audio track(s), {mins} min")

    for s in info["subs"]:
        tags = s.get("tags") or {}
        tag = tags.get("language", "und")
        lang = from_alpha3b(tag)
        hit = lang is not None and any(lang.alpha3 == want.alpha3 for want in languages)
        ocr = is_ocr_title(tags.get("title"))
        if ocr:
            mark = "  <- OCR, to be replaced" if hit else ""
            eprint(f"  embedded subtitle: {tag} (OCR text){mark}")
            continue  # a stand-in, not a subtitle worth keeping over a real one
        mark = "  <- same language" if hit else ""
        eprint(f"  embedded subtitle: {tag} ({s.get('codec_name')}){mark}")
        if lang is not None:
            embedded.add(lang.alpha3)
    return embedded


def from_alpha3b(tag: str | None) -> Language | None:
    """The Language of a Matroska/ffprobe language tag (ISO 639-2/B), or None."""
    if not tag or tag == "und":
        return None
    try:
        return Language.fromcode(tag, "alpha3b")
    except (ValueError, LanguageReverseError):
        return None


def is_ocr_title(title: str | None) -> bool:
    """True for a text track dvd-to-mkv.sh made with OCR ("English (OCR)")."""
    return bool(title) and title.rstrip().endswith(OCR_SUFFIX)


def output_path(movie: Path, lang: Language) -> Path:
    return movie.with_name(f"{movie.stem}.{lang}.srt")


# ------------------------------------------------------- 2. search and ranking

def names_series(guess) -> bool:
    """True if an episode's file name starts with its series ("Dark 03"), not
    with the number ("03 - Ghosts", where guessit takes "Ghosts" as the title)."""
    title, episode = guess.matches.get("title"), guess.matches.get("episode")
    return bool(title) and (not episode or title[0].start < episode[0].start)


def path_titles(movie: Path, root: Path, is_episode: bool) -> list[str]:
    """Titles to search made of the folder names from root down plus the file's.

    The full path comes first, then without its outermost folder, and so on:
    "Sci-Fi/Dune/Part Two.mkv" -> "Sci-Fi Dune Part Two", "Dune Part Two".
    """
    parts = []
    for folder in reversed([root / p for p in movie.relative_to(root).parents]):
        # The user's home or a drive's top folder names the person or the
        # drive, not the movie.
        if folder == Path.home() or folder.is_mount() or GENERIC_FOLDER.fullmatch(folder.name):
            continue
        guess = guessit(folder.name)
        if "title" in guess or "season" not in guess:
            parts.append(str(guess.get("title", folder.name)))

    guess = guessit(movie.name)
    if is_episode:
        named = names_series(guess)
    else:
        # A bare number is a ripper's name, unless guessit takes it for a year.
        named = "year" in guess or not GENERIC_FILE.fullmatch(movie.stem)
    folders = len(parts)
    if named:
        parts.append(str(guess.get("title", movie.stem)))

    # Skip a folder whose name is repeated further in ("Dark/Dark 03.mkv").
    clean = [f" {sanitize(p)} " for p in parts]
    kept = [i for i in range(len(parts)) if not any(clean[i] in later for later in clean[i + 1:])]
    # The file name by itself is the normal search.
    return [" ".join(parts[i] for i in kept[n:]) for n in range(len(kept)) if kept[n] < folders]


def guess_from_folders(movie: Path) -> Video:
    """An episode whose number guessit only finds in the file name alone, as in
    "Show/Season 1/01 - Pilot.mkv"; the series and season come from the folders."""
    full, name = guessit(str(movie)), guessit(movie.name)
    guess = {**full, "type": "episode"}
    guess.pop("episode_title", None)
    for key in ("season", "episode"):
        if key in name:
            guess[key] = name[key]
    if names_series(name):
        guess["title"] = name["title"]
    video = Video.fromguess(str(movie), guess)  # GuessingError if still incomplete
    video.size = movie.stat().st_size
    return video


def identify(movie: Path, root: Path | None) -> tuple[Video, list[str]]:
    """The video, and the titles its folders suggest (when found under root)."""
    try:
        video = scan_video(str(movie))
    except GuessingError:
        if root is None:
            raise
        video = guess_from_folders(movie)
    if isinstance(video.year, list):
        # "Show (2019-2024)": providers know a series by its first year. On a
        # movie the range is the collection's, not the movie's.
        video.year = min(video.year) if isinstance(video, Episode) else None
    titles = path_titles(movie, root, isinstance(video, Episode)) if root else []
    refine(video, refiners=REFINERS)  # failures are just logged
    is_episode = isinstance(video, Episode)
    what = video.series if is_episode else video.title
    if video.year:
        what += f" ({video.year})"
    if is_episode:
        what += f" S{video.season:02d}" + "".join(f"E{n:02d}" for n in video.episodes)
        if video.title:
            what += f" - {video.title}"
    eprint(f"  identified as {'episode' if is_episode else 'movie'}: {what}")
    known = sanitize(video.series if is_episode else video.title)
    return video, [t for t in titles if sanitize(t) != known]


def retitled(video: Video, title: str) -> Video:
    """A copy of video that providers search by this title only."""
    other = copy.copy(video)
    if isinstance(other, Episode):
        other.series, other.alternative_series = title, []
    else:
        other.title, other.alternative_titles = title, []
    other.hashes, other.external_ids = {}, {}
    return other


# (name, year) -> IMDb id of the series looked up by short_series_id.
SHORT_SERIES: dict[tuple[str, int], str | None] = {}


def short_series_id(pool: ProviderPool, video: Episode, lang: Language) -> str | None:
    """The IMDb id of a series whose name is too short to search by ("ER").

    With its first year the name is long enough, but the year is compared with
    each episode's, so that finds the first episode only: enough to learn the id.
    """
    key = (video.series, video.year)
    if key not in SHORT_SERIES:
        try:
            found = pool["opensubtitlescom"].query({lang, Language("eng")},
                                                   query=f"{video.series} {video.year}",
                                                   season=1, episode=1)
        except Exception as exc:  # noqa: BLE001 - network, quota...; asked again next time
            logging.getLogger(__name__).info("series lookup failed: %s", exc)
            return None
        SHORT_SERIES[key] = next((s.series_imdb_id for s in found if s.series_imdb_id
                                  and sanitize(s.series_title or "") == sanitize(video.series)), None)
    return SHORT_SERIES[key]


def ranked_candidates(pool: ProviderPool, video: Video, lang: Language,
                      titles: list[str]) -> list:
    subs = {(s.provider_name, s.id): s for s in pool.list_subtitles(video, {lang})}
    is_episode = isinstance(video, Episode)
    name = video.series if is_episode else video.title
    if len(name) < 3 and "opensubtitlescom" in pool.providers:
        # OpenSubtitles.com refuses searches under 3 letters ("ER", "Up"), the
        # hash search along with them.
        if video.year:
            pool.failed_providers.discard("opensubtitlescom")
            longer = copy.copy(video)
            setattr(longer, "series" if is_episode else "title", f"{name} {video.year}")
            if is_episode and (series_id := short_series_id(pool, video, lang)):
                longer.external_ids = {**video.external_ids, "series_imdb_id": series_id}
            for s in pool.list_subtitles_provider("opensubtitlescom", longer, {lang}).subtitles:
                subs.setdefault((s.provider_name, s.id), s)
        else:
            eprint(f'  "{name}" is too short for OpenSubtitles.com; add the year to the file name.')
    by_path = []
    wanted = "series" if isinstance(video, Episode) else "title"
    for title in titles:
        eprint(f"  searching by folder: {title}")
        other = retitled(video, title)
        by_path.append(other)
        # bsplayer only searches by hash, so it has nothing to add here.
        found = [s for name in pool.providers
                 if name != "bsplayer" and name not in pool.discarded_providers
                 for s in pool.list_subtitles_provider(name, other, {lang}).subtitles]
        for s in found:
            subs.setdefault((s.provider_name, s.id), s)
        # Providers match loosely: results alone do not mean the title was right.
        if any(wanted in s.get_matches(other) for s in found):
            break

    def rank(sub) -> tuple[int, int]:
        score = compute_score(sub, video, hearing_impaired=False)
        path_score = max((compute_score(sub, v, hearing_impaired=False) for v in by_path),
                         default=0)
        # On a tie the folder title, being more specific, decides.
        return max(score, path_score), path_score

    scored = sorted(((rank(s), s) for s in subs.values()), key=lambda pair: pair[0], reverse=True)
    return [(score, sub) for (score, _), sub in scored]


# How a subtitle's episode title compares with the video's.
WRONG, DOUBTFUL, UNKNOWN, RIGHT = range(4)


def words(text: str) -> str:
    """Lower-case words with one space around each, to look for whole phrases."""
    return " " + re.sub(r"[\W_]+", " ", re.sub(r"['’]", "", text.lower())).strip() + " "


# ------------------------------------------------------- subtitles already on disk

TEXT_SUBS = {".srt", ".ass", ".ssa", ".vtt"}
# Words after the language in a file name that do not change it.
SUB_NOTES = {"sdh", "cc", "hi", "full", "default", "forced"}
# Other spellings of a language or a country in subtitle file names.
LANGUAGE_NAMES = {"por": {"portugues"}, "spa": {"espanol"}, "fra": {"francais"},
                  "deu": {"deutsch"}, "ita": {"italiano"}}
COUNTRY_NAMES = {"BR": {"brazilian", "brasil", "brasileiro", "pob", "ptbr"},
                 "PT": {"european", "europeu", "ptpt"}}
# Words of one Portuguese and not of the other: releases call both "Portuguese".
BRAZILIAN = re.compile(r"\b(vocês?|ônibus|trem|celular|banheiro|garot[oa]s?|café da manhã|"
                       r"(estou|está|estão|estava) \w+ndo|econômic\w+|gênio|bebê|time|esporte)\b")
EUROPEAN = re.compile(r"\b(tu|estás|tens|queres|podes|sabes|contigo|autocarro|comboio|telemóvel|"
                      r"casa de banho|rapariga|miúd[oa]s?|(estou|está|estão|estava) a \w+r|"
                      r"económic\w+|génio|bebé|equipa|desporto|connosco|facto)\b")


class FolderSubtitle(Subtitle):
    """A subtitle file already on disk, as if a provider had just sent it."""

    provider_name = "folder"

    def __init__(self, language: Language, path: Path) -> None:
        super().__init__(language, path.name)
        self.path = path
        self.content = path.read_bytes()

    @property
    def info(self) -> str:
        return f"{self.path.parent.name}/{self.path.name}"

    def get_matches(self, video: Video) -> set[str]:
        return set()


def unaccented(text: str) -> str:
    text = unicodedata.normalize("NFKD", text)
    return "".join(c for c in text if not unicodedata.combining(c)).lower()


def named_language(name: str, lang: Language) -> tuple[bool, str | None]:
    """(is in this language, its country if named) for a file name's ending:
    "25_Portuguese", "Movie.pt-BR", "Movie.eng.sdh"."""
    tokens = [t for t in re.split(r"[\W_]+", unaccented(name)) if t]
    while tokens and (tokens[-1] in SUB_NOTES or tokens[-1].isdecimal()):
        tokens.pop()
    codes = {lang.name.lower(), lang.alpha3} | LANGUAGE_NAMES.get(lang.alpha3, set())
    for code in ("alpha2", "alpha3b"):
        try:
            codes.add(getattr(lang, code))
        except LanguageConvertError:
            pass
    if not tokens:
        return False, None
    countries = {n: c for c, names in COUNTRY_NAMES.items() for n in names} \
        if lang.alpha3 == "por" else {}
    last = tokens[-1]
    if last in countries:
        return True, countries[last]
    if len(tokens) > 1 and tokens[-2] in codes:
        for country in COUNTRIES:
            if last in (country.lower(), COUNTRIES[country].lower()):
                return True, country
    return last in codes, None


def subs_folders(movie: Path, root: Path | None, name: str) -> list[Path]:
    """The folders of that name beside the video or above it, up to root."""
    top = root or movie.parent.parent
    near = [p for p in movie.parents if p == top or top in p.parents]
    return [p / name for p in near if (p / name).is_dir()]


def folder_files(movie: Path, folder: Path, only_video: bool) -> list[tuple[Path, str]]:
    """The subtitle files for this video, each with the part of its name to read
    the language from."""
    def episode(name: str) -> tuple[int, ...] | None:
        found = re.search(r"s(\d{1,2})[ ._-]*e(\d{1,3})|\b(\d{1,2})x(\d{2,3})\b", name, re.IGNORECASE)
        return tuple(int(n) for n in found.groups() if n) if found else None

    def belongs(name: str) -> bool:
        # The character after the name: "Movie 2.srt" is not for "Movie.mkv",
        # but "Movie.en.srt" is.
        if name == movie.stem or re.match(re.escape(movie.stem) + r"[._-]", name):
            return True
        return episode(movie.stem) is not None and episode(name) == episode(movie.stem)

    files = []
    for entry in sorted(folder.iterdir()):
        if entry.is_dir():
            if belongs(entry.name):
                files += [(f, f.stem) for f in sorted(entry.iterdir())]
        elif belongs(entry.stem) or (only_video and episode(entry.stem) is None):
            files.append((entry, entry.stem.removeprefix(movie.stem)))
    return [(f, name) for f, name in files
            if f.suffix.lower() in TEXT_SUBS and f.is_file() and not f.name.startswith(".")
            and "forced" not in re.split(r"[\W_]+", name.lower())]


def portuguese_of(text: str) -> str | None:
    """BR or PT, by the words used; None when they do not tell clearly."""
    text = text.lower()
    brazilian, european = len(BRAZILIAN.findall(text)), len(EUROPEAN.findall(text))
    if brazilian + european < 5:
        return None
    share = brazilian / (brazilian + european)
    return "BR" if share >= 0.75 else "PT" if share <= 0.25 else None


def from_folder(movie: Path, video: Video, root: Path | None, name: str, lang: Language,
                only_video: bool) -> list[Candidate]:
    """What a --subs-folder has for this video in one language, best first."""
    folders = subs_folders(movie, root, name)
    if not folders:
        eprint(f"  no folder {name} near this video.")
        return []
    found: list[tuple[Candidate, int]] = []
    for path, label in (f for folder in folders for f in folder_files(movie, folder, only_video)):
        matches, country = named_language(label, lang)
        if not matches:
            continue
        sub = FolderSubtitle(lang, path)
        if not sub.is_valid() or not to_srt(sub, video):
            eprint(f"  {sub.info}: not a readable subtitle, skipping")
            continue
        c = Candidate(sub, 0, UNKNOWN)
        if lang.country is not None:
            if country is None and lang.alpha3 == "por":
                country = portuguese_of(sub.text)
            if country is None:
                c.doubt = f"it may not be {track_title(lang)}"
            elif country != lang.country.alpha2:
                continue
        found.append((c, sub.content.count(b"-->")))
    # One with far fewer lines only has the signs or the foreign dialogue.
    longest = max((lines for _, lines in found), default=0)
    found = [(c, lines) for c, lines in found if lines >= longest / 3]
    sdh = re.compile(r"[\W_](sdh|cc|hi)\b", re.IGNORECASE)
    found.sort(key=lambda f: (bool(f[0].doubt), bool(sdh.search(f[0].sub.path.stem))))
    where = ", ".join(str(f) for f in folders)
    eprint(f"  {len(found)} {lang} subtitle(s) in {where}" if found
           else f"  no {lang} subtitle in {where}; searching online.")
    return [c for c, _ in found]


@functools.cache  # asked again for every video of a show
def episode_title(movie: Path) -> str | None:
    """The episode's title in a file name, as words(): "S01E01 Cruelty.mkv"."""
    guess = guessit(movie.name)
    if "episode" not in guess:
        return None
    title = guess.get("episode_title") or (None if names_series(guess) else guess.get("title"))
    if isinstance(title, list):
        title = " ".join(map(str, title))
    return words(str(title)) if title and re.search(r"[^\W\d_]", str(title)) else None


def other_episodes(movie: Path, movies: list[Path]) -> set[str]:
    """Titles of the same show's other episodes, among the videos of this run."""
    def show(path: Path) -> Path:
        season = GENERIC_FOLDER.fullmatch(path.parent.name)
        return path.parent.parent if season else path.parent

    titles = {episode_title(m) for m in movies if m != movie and show(m) == show(movie)}
    return titles - {None, episode_title(movie)}


def check_episode(sub, video: Video, own: str | None, others: set[str]) -> int:
    """Whether a subtitle is for this episode, going by episode titles.

    Season numbers cannot settle it: sites split some series into seasons
    differently. The release name was given by who made the subtitle; the title
    the site filed it under follows the site's numbering, so it only raises doubt.
    """
    if not isinstance(video, Episode) or own is None:
        return UNKNOWN
    if "hash" in sub.get_matches(video):
        return RIGHT  # made for this very file
    series = words(video.series)
    # A title inside this episode's or the series' name would match by accident.
    others = {t for t in others if t not in own and t not in series}
    release = words(" ".join(str(getattr(sub, a, None) or "") for a in ("release", "file_name"))
                    + " " + " ".join(getattr(sub, "releases", None) or []))
    filed = words(str(getattr(sub, "movie_title", None) or ""))
    if own in release and own not in series:
        return RIGHT
    if any(t in release for t in others):
        return WRONG
    if own in filed:
        return RIGHT
    return DOUBTFUL if any(t in filed for t in others) else UNKNOWN


def similarity(video: Video, titles: list[str], sub, episode: int) -> float:
    """How alike the video's title and the subtitle's are, from 0 to 1.

    The subtitle's is the one the site gives or the one in its release name,
    whichever is closer. Not subliminal's score: that mostly counts season
    numbers, year and resolution, which a wrong subtitle can match too.
    """
    is_episode = isinstance(video, Episode)
    named = video.series if is_episode else video.title
    # In "Dune/Part Two.mkv" guessit's "Dune" comes from the folder and is only
    # part of the title; the folder titles have all of it.
    wanted = [*titles]
    if not titles or words(named) in words(Path(video.name).stem):
        wanted.append(named)

    site = getattr(sub, "series_title", None) if is_episode else getattr(sub, "movie_title", None)
    found = [site or getattr(sub, "title", None) or getattr(sub, "movie_name", None)]
    if is_episode and episode == RIGHT and site:
        # The episode's title matches, so a missing subtitle of the series is
        # fine: "Demon Slayer" for "Demon Slayer: Kimetsu no Yaiba".
        found.append(site.split(":")[0])
    for name in {getattr(sub, "release", None), *(getattr(sub, "releases", None) or [])} - {None, ""}:
        found.append(guessit(name).get("title"))

    def plain(text) -> str:
        text = unicodedata.normalize("NFKD", str(text))
        return words("".join(c for c in text if not unicodedata.combining(c)))

    return max((difflib.SequenceMatcher(None, plain(w), plain(f), autojunk=False).ratio()
                for w in wanted for f in found if f), default=0.0)


@dataclass
class Candidate:
    sub: object
    score: int
    episode: int  # WRONG, DOUBTFUL, UNKNOWN or RIGHT
    alike: float | None = None  # title similarity, with --partial-match only
    doubt: str = ""  # why it needs a human eye; empty when it does not


@dataclass
class Job:
    """A video with what was found for it, waiting to be downloaded and embedded."""
    movie: Path
    video: Video
    found: dict[Language, list[Candidate]] = field(default_factory=dict)
    chosen: set[Language] = field(default_factory=set)  # languages the user picked for

    def doubtful(self) -> list[Language]:
        return [lang for lang, candidates in self.found.items()
                if all(c.doubt for c in candidates)]


def judge(sub, score: int, video: Video, titles: list[str], own: str | None,
          others: set[str], partial_match: float | None) -> Candidate:
    episode = check_episode(sub, video, own, others)
    c = Candidate(sub, score, episode)
    if episode == WRONG:
        c.doubt = "made for another episode"
    elif episode == DOUBTFUL:
        c.doubt = f'the site files it under another episode, "{sub.movie_title}"'
    if partial_match is None:
        return c
    c.alike = similarity(video, titles, sub, episode)
    if "hash" in sub.get_matches(video):
        c.doubt = ""  # made for this very file, whatever it is called
    elif not c.doubt and c.alike < partial_match:
        c.doubt = f"its title matches only {c.alike:.0%}"
    return c


def wanted(movie: Path, lang: Language, opts, embedded: set[str]) -> bool:
    """False if the movie already has a subtitle in this language."""
    dest = output_path(movie, lang)
    if opts.force:
        return True
    if dest.exists():
        eprint(f"\n> [{lang}] {dest.name} already exists; use --force to replace it.")
        return False
    if opts.embed and lang.alpha3 in embedded:
        eprint(f"\n> [{lang}] the movie already has an embedded {lang.name} subtitle; "
               f"use --force to add another.")
        return False
    return True


def search(movie: Path, video: Video, titles: list[str], pool: ProviderPool, lang: Language,
           others: set[str], partial_match: float | None) -> list[Candidate]:
    """Everything found in one language, best first; other episodes' come last."""
    eprint(f"\n> [{lang}] searching...")
    own = episode_title(movie)
    pool.failed_providers.clear()
    candidates = [judge(sub, score, video, titles, own, others, partial_match)
                  for score, sub in ranked_candidates(pool, video, lang, titles)]
    # Stable: within each group the score order stays.
    if partial_match is None:
        candidates.sort(key=lambda c: c.episode, reverse=True)
    else:
        candidates.sort(key=lambda c: (not c.doubt, c.episode, c.alike), reverse=True)
    if not candidates:
        eprint(f"  no {lang} subtitle found.")
        if pool.failed_providers:
            eprint(f"  search failed at: {', '.join(sorted(pool.failed_providers))}; "
                   f"it may have one (-v shows why).")
    return candidates


# ------------------------------------------------------ asking about the doubtful

def ask(text: str) -> str:
    """One answer from the terminal. The prompt goes to stderr: stdout is for piping."""
    eprint(text, end="", flush=True)
    line = sys.stdin.readline()
    if not line:
        raise EOFError
    return line.strip().lower()


def show_candidates(candidates: list[Candidate]) -> None:
    for n, c in enumerate(candidates, 1):
        sub = c.sub
        filed = " - ".join(str(t) for t in (getattr(sub, "series_title", None),
                                            getattr(sub, "movie_title", None))
                           if t and t != "None")
        season, episode = getattr(sub, "series_season", None), getattr(sub, "series_episode", None)
        if season is not None and episode is not None:
            filed += f" (S{season:02d}E{episode:02d})"
        count = getattr(sub, "download_count", None)
        details = [sub.provider_name]
        if c.alike is not None:
            details.insert(0, f"{c.alike:.0%} title match")
        if count is not None:
            details.append(f"{count} downloads")
        if c.episode == WRONG:
            details.append("ANOTHER EPISODE")
        eprint(f"  {n:2}. {sub.info}")
        if filed:
            eprint(f"      filed as: {filed}")
        eprint(f"      {', '.join(details)}")


def preview(pool: ProviderPool, video: Video, sub) -> None:
    """Some lines from the middle of a subtitle, away from credits and openings."""
    if not download(pool, video, sub):
        return
    lines = [" / ".join(e.plaintext.split("\n")) for e in pysubs2.SSAFile.from_string(
        sub.content.decode("utf-8"), format_="srt").events]
    middle = max(0, len(lines) // 2 - 4)
    for line in lines[middle:middle + 8]:
        eprint(f"        {line}")


def choose(job: Job, lang: Language, pool: ProviderPool) -> Candidate | None:
    """The candidate the user picks for a video, None to skip it. EOFError: skip them all."""
    everything = job.found[lang]
    # Those naming another episode stay hidden until asked for: the video
    # itself may be the misnamed one.
    listed = [c for c in everything if c.episode != WRONG][:LISTED]
    eprint(f"\n== {job.movie.name} [{lang}]")
    if not listed:
        eprint("  every candidate names another episode; \"a\" lists them.")
    show_candidates(listed)
    while True:
        more = f", a = all {len(everything)}" if len(listed) < len(everything) else ""
        answer = ask(f"  number = use it, p number = preview (uses a download){more}, "
                     f"Enter = skip, q = skip the rest: ")
        if not answer:
            return None
        if answer == "q":
            raise EOFError
        if answer == "a":
            # The ones already listed keep their numbers.
            listed = listed + [c for c in everything if not any(c is seen for seen in listed)]
            show_candidates(listed)
            continue
        number = answer.removeprefix("p").strip()
        if not number.isdecimal() or not 1 <= int(number) <= len(listed):
            eprint("  not one of the options.")
        elif answer.startswith("p"):
            preview(pool, job.video, listed[int(number) - 1].sub)
        else:
            return listed[int(number) - 1]


def ask_all(jobs: list[Job], pool: ProviderPool) -> None:
    """Ask about each doubtful video in turn; the choices end up in the jobs."""
    questions = [(job, lang) for job in jobs for lang in job.doubtful()]
    eprint(f"\n{len(questions)} subtitle(s) in doubt. Choose for each; "
           f"the downloads start after the last one.")
    stopped = False
    for job, lang in questions:
        pick = None
        if not stopped:
            try:
                pick = choose(job, lang, pool)
            except (EOFError, KeyboardInterrupt):
                eprint("\n  skipping the rest.")
                stopped = True
        job.found[lang] = [pick] if pick else []
        if pick:
            job.chosen.add(lang)


# ----------------------------------------------------------------- 3. syncing

def pgs_cues(sup: bytes) -> list[tuple[float, float]]:
    """(start, end) seconds of each picture in a PGS (.sup) stream.

    Every Presentation Composition Segment replaces what is on screen: one
    with objects starts a cue, one without clears it.
    """
    cues, start, i = [], None, 0
    while i + 13 <= len(sup) and sup[i:i + 2] == b"PG":
        pts = int.from_bytes(sup[i + 2:i + 6], "big") / 90000
        kind = sup[i + 10]
        size = int.from_bytes(sup[i + 11:i + 13], "big")
        if kind == 0x16 and size >= 11:  # PCS; byte 10 = number of objects shown
            if start is not None:
                cues.append((start, pts))
                start = None
            if sup[i + 13 + 10] > 0:
                start = pts
        i += 13 + size
    return [(a, b) for a, b in cues if b - a > 0.3]  # drop fade/refresh slivers


def disc_reference(movie: Path, tmpdir: Path) -> Path | None:
    """Timings of the movie's own image subtitles (Blu-ray PGS), as an SRT.

    A disc subtitle was timed against this exact cut and framerate, so it is a
    far better sync reference than the audio: speech detection on a loud 7.1
    mix can lock onto music and effects, and with a subtitle made for a 25 fps
    release it found a wrong offset and framerate. ffsubsync only reads the
    timings, so the text is a placeholder. The track with the most cues wins
    (a forced-only track has a handful). None if there is no usable PGS track.
    """
    pgs = [s for s in probe(movie)["subs"] if s.get("codec_name") == "hdmv_pgs_subtitle"]
    if not pgs:
        return None
    cmd = ["ffmpeg", "-v", "error", "-nostdin", "-y", "-i", str(movie)]
    for n, s in enumerate(pgs):
        cmd += ["-map", f"0:{s['index']}", "-c", "copy", "-f", "sup", str(tmpdir / f"ref{n}.sup")]
    if subprocess.run(cmd, capture_output=True).returncode != 0:
        return None
    best: list[tuple[float, float]] = []
    for n in range(len(pgs)):
        sup = tmpdir / f"ref{n}.sup"
        cues = pgs_cues(sup.read_bytes()) if sup.exists() else []
        sup.unlink(missing_ok=True)
        if len(cues) > len(best):
            best = cues
    if len(best) < 100:  # forced/sign tracks only: too sparse to sync a full subtitle
        return None
    ref = pysubs2.SSAFile()
    ref.events = [pysubs2.SSAEvent(start=int(a * 1000), end=int(b * 1000), text=".")
                  for a, b in best]
    out = tmpdir / "reference.srt"
    ref.save(str(out), format_="srt")
    eprint(f"  sync reference: the movie's own subtitle timings ({len(best)} cues)")
    return out


def extract_audio(movie: Path, tmpdir: Path) -> Path:
    """The first audio track as a small WAV, so the movie is read only once."""
    out = tmpdir / "audio.wav"
    proc = subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-y", "-i", str(movie),
                           "-map", "0:a:0", "-ac", "1", "-ar", "16000", str(out)],
                          capture_output=True, text=True)
    if proc.returncode != 0:
        raise Fail(f"cannot read the audio of {movie.name}: {proc.stderr.strip()[-300:]}")
    return out


def voice_starts(wav: Path) -> np.ndarray:
    """How strongly sound sets in at voice frequencies, every 10 ms."""
    size, hop, back = 512, 160, 8
    window = np.hanning(size).astype(np.float32)
    rises, tail = [np.zeros(back)], np.zeros((0, 102), np.float32)
    with wave.open(str(wav)) as audio:
        samples = np.zeros(0, np.float32)
        while chunk := audio.readframes(hop * 6000):
            samples = np.concatenate([samples, np.frombuffer(chunk, np.int16) / np.float32(32768)])
            if len(samples) < size:
                continue
            frames = np.lib.stride_tricks.sliding_window_view(samples, size)[::hop]
            spectrum = np.abs(np.fft.rfft(frames * window, axis=1))
            samples = samples[len(frames) * hop:]
            bands = np.concatenate([tail, np.log1p(200 * spectrum[:, 8:110])])  # 250-3400 Hz
            rises.append(np.maximum(bands[back:] - bands[:-back], 0).mean(axis=1))
            tail = bands[-back:]
    rise = np.concatenate(rises)
    return (rise - rise.mean()) / (rise.std() or 1.0)


def lag(voices: np.ndarray, starts: np.ndarray, reach: float = 10.0) -> tuple[float, float]:
    """(seconds the lines should move, how clearly) to begin where voices do.

    The clearness is how far the best shift stands out from the rest, in
    standard deviations, less the same for the second best.
    """
    shifts = np.arange(-int(reach * 100), int(reach * 100) + 1)
    at = np.round(starts * 100).astype(int)
    scores = np.zeros(len(shifts))
    for i, shift in enumerate(shifts):
        frames = at + shift
        frames = frames[(frames >= 0) & (frames < len(voices))]
        if len(frames):
            scores[i] = voices[frames].mean()
    smooth = np.hanning(21) / np.hanning(21).sum()
    scores = np.convolve(scores, smooth, "same")
    best = int(scores.argmax())
    others = scores[np.abs(shifts - shifts[best]) > 50]
    return shifts[best] / 100 - LEAD_IN, float((scores[best] - others.max()) / (scores.std() or 1.0))


def fit(voices: np.ndarray, srt: Path) -> tuple[float, float] | None:
    """(offset, speed) that lines a subtitle up with the voices, None if unclear."""
    starts = np.array(sorted({e.start for e in pysubs2.load(str(srt), encoding="utf-8").events
                              if not e.is_comment})) / 1000
    if not len(starts):
        return None
    for reach, enough in ((10.0, CLEAR), (60.0, CLEAR_FAR)):
        tries = [(*lag(voices, starts * speed, reach), speed) for speed in SPEEDS]
        offset, clearness, speed = max(tries, key=lambda t: t[1])
        if clearness >= enough:
            return offset, speed
    return None


def retime(srt: bytes, offset: float, speed: float) -> bytes:
    """An SRT with every time t moved to t * speed + offset; nothing else changes."""
    def moved(match: re.Match) -> str:
        h, m, s, ms = (int(n) for n in match.groups())
        t = max(0, round((h * 3600000 + m * 60000 + s * 1000 + ms) * speed + offset * 1000))
        return f"{t // 3600000:02d}:{t // 60000 % 60:02d}:{t // 1000 % 60:02d},{t % 1000:03d}"

    time = re.compile(r"(\d+):(\d\d):(\d\d)[,.](\d{3})")
    return "".join(time.sub(moved, line) if "-->" in line else line
                   for line in srt.decode("utf-8").splitlines(keepends=True)).encode("utf-8")


def sync(reference: Path, srt_in: Path, srt_out: Path) -> dict:
    """Run ffsubsync against the disc subtitle timings or the extracted audio."""
    from ffsubsync.ffsubsync import make_parser, run

    return run(make_parser().parse_args([str(reference), "-i", str(srt_in), "-o", str(srt_out)]))


def align(sub, raw: Path, reference: Path, voices: np.ndarray | None) -> tuple[bytes, float, float] | None:
    """(subtitle in sync, offset, speed) or None if it cannot be aligned.

    With the disc's own timings ffsubsync is exact. Against audio it is not:
    laughter and music count as speech, and good subtitles came out up to 1.6 s
    off. So the voices decide when they are clear, and ffsubsync only when not.
    """
    if voices is not None:
        if found := fit(voices, raw):
            return retime(sub.content, *found), *found
        if isinstance(sub, FolderSubtitle):
            eprint("    the voices are not clear enough to check it; keeping its own timing")
            return sub.content, 0.0, 1.0
        eprint("    the voices are not clear enough; using ffsubsync, which may be a second or two off")
    fixed = raw.with_suffix(".synced.srt")
    result = sync(reference, raw, fixed)
    if result.get("retval") or not result.get("sync_was_successful"):
        return None
    return (fixed.read_bytes(), result.get("offset_seconds") or 0.0,
            result.get("framerate_scale_factor") or 1.0)


def max_shift(srt: Path, offset: float, scale: float) -> float:
    """Largest distance, in seconds, any line moves under ffsubsync's fix.

    The fix is linear (t -> t*scale + offset), so the extremes are the first
    and the last line. A tiny framerate factor on a short clip moves nothing;
    the same factor over two hours can drift several seconds.
    """
    events = pysubs2.load(str(srt), encoding="utf-8").events
    if not events:
        return abs(offset)
    ends = (min(e.start for e in events) / 1000, max(e.end for e in events) / 1000)
    return max(abs(t * scale + offset - t) for t in ends)


def to_srt(sub, video: Video) -> bool:
    """Some providers serve .ass/.sub; normalise to UTF-8 SRT."""
    try:
        sub.convert(output_format="srt", output_encoding="utf-8", fps=video.frame_rate)
    except Exception as exc:  # noqa: BLE001 - malformed files
        logging.getLogger(__name__).info("cannot convert %s: %s", sub.id, exc)
        return False
    return True


def download(pool: ProviderPool, video: Video, sub) -> bool:
    """Download a subtitle as UTF-8 SRT, once: a previewed one is not fetched again."""
    if sub.content:
        return True
    label = f"{sub.provider_name}:{sub.id}"
    if not pool.download_subtitle(sub) or not sub.is_valid():
        eprint(f"  - {label}: download failed or invalid, skipping")
        sub.content = None
        return False
    if not to_srt(sub, video):
        eprint(f"  - {label}: cannot convert to SRT, skipping")
        sub.content = None
        return False
    return True


def fetch(job: Job, pool: ProviderPool, lang: Language, opts,
          reference: Path, voices: np.ndarray | None) -> tuple[bool, Path | None]:
    """Download and sync one language, from the best candidate down.

    Returns (ok, path of a synced .srt ready to embed, or None).
    """
    movie, video = job.movie, job.video
    dest = output_path(movie, lang)
    chosen = lang in job.chosen
    candidates = job.found[lang]
    if not chosen:
        usable = [c for c in candidates if c.episode != WRONG or not c.doubt]
        if len(usable) < len(candidates):
            eprint(f"  {len(candidates) - len(usable)} candidate(s) left out: made for another episode")
        if not usable:
            eprint(f"  no {lang} subtitle found for this episode.")
            return False, None
        candidates = usable

    max_score = get_scores(video)["hash"]
    if not chosen:
        eprint(f"  {len(candidates)} candidate(s); trying up to {opts.tries}")

    best_unsynced: bytes | None = None
    with tempfile.TemporaryDirectory(prefix="fetch-subtitle-") as tmp:
        tmpdir = Path(tmp)
        tried = 0
        for c in candidates:
            sub, score = c.sub, c.score
            if tried >= opts.tries:
                break
            # The pool drops a provider after an error (bad login, quota...);
            # its remaining candidates can no longer be downloaded.
            if sub.provider_name in pool.discarded_providers and not sub.content:
                continue
            label = f"{sub.provider_name}:{sub.id}"
            if not download(pool, video, sub):
                continue
            tried += 1

            hash_note = ", hash match" if "hash" in sub.get_matches(video) else ""
            if isinstance(sub, FolderSubtitle):
                eprint(f"  - {sub.info}")
            else:
                eprint(f"  - {sub.info}\n    {label} (score {score}/{max_score}{hash_note})")

            raw = tmpdir / f"cand{tried}.srt"
            raw.write_bytes(sub.content)
            if best_unsynced is None:
                best_unsynced = sub.content

            eprint(f"    checking sync against {'the disc subtitle' if voices is None else 'the audio'}...")
            aligned = align(sub, raw, reference, voices)
            if aligned is None:
                eprint("    ffsubsync could not align it")
                continue

            fixed, offset, scale = aligned
            shift = max_shift(raw, offset, scale)
            if shift < opts.tolerance:
                eprint(f"    already in sync (lines would move at most {shift:.3f}s)")
                dest.write_bytes(sub.content)
            else:
                scale_note = f", framerate x{scale:.5f}" if abs(scale - 1.0) >= 1e-4 else ""
                eprint(f"    corrected: offset {offset:+.3f}s{scale_note} "
                       f"(lines moved up to {shift:.2f}s)")
                dest.write_bytes(fixed)
            eprint(f"  saved {dest}")
            if c.doubt and not chosen:
                # Beside the movie, like an unsynced one: easy to check and delete.
                eprint(f"  CHECK IT: {c.doubt}; not embedded.")
                print(dest)
                return False, None
            return True, dest

    if best_unsynced is not None and opts.keep_unsynced:
        dest.write_bytes(best_unsynced)
        # Kept beside the movie, never embedded: an unsynced subtitle should be
        # easy to delete.
        eprint(f"  no candidate could be synced; saved the best one UNSYNCED: {dest}")
        print(dest)
        return False, None
    eprint(f"  no {lang} candidate could be synced; nothing saved (see --keep-unsynced).")
    return False, None


# ---------------------------------------------------------------- 4. embedding

def track_title(lang: Language) -> str:
    country = getattr(lang, "country", None)
    return f"{lang.name} ({country.name.title()})" if country else lang.name


def mkvmerge_cmd(src: Path, out: Path, subs: list[tuple[Language, Path]]) -> tuple[list[str], int]:
    """The mkvmerge command, and how many tracks it leaves out.

    The OCR text tracks (dvd-to-mkv.sh) of the languages being added are
    left out: the fetched subtitle replaces them.
    """
    cmd = ["mkvmerge", "--quiet", "-o", str(out)]
    replacing = {lang.alpha3 for lang, _ in subs}
    drop = []
    info = json.loads(subprocess.run(["mkvmerge", "-J", str(src)], check=True,
                                     capture_output=True, text=True).stdout)
    for track in info.get("tracks", []):
        if track.get("type") != "subtitles":
            continue
        props = track.get("properties") or {}
        lang = from_alpha3b(props.get("language"))
        if is_ocr_title(props.get("track_name")) and lang and lang.alpha3 in replacing:
            drop.append(str(track["id"]))
        else:
            # Only the new subtitle should be shown by default.
            cmd += ["--default-track-flag", f"{track['id']}:no"]
    if drop:
        cmd += ["--subtitle-tracks", "!" + ",".join(drop)]
    cmd.append(str(src))
    for i, (lang, srt) in enumerate(subs):
        cmd += ["--language", f"0:{lang}", "--track-name", f"0:{track_title(lang)}",
                "--default-track-flag", f"0:{'yes' if i == 0 else 'no'}",
                "--sub-charset", "0:UTF-8", str(srt)]
    return cmd, len(drop)


def ffmpeg_cmd(src: Path, out: Path, subs: list[tuple[Language, Path]],
               existing_subs: int) -> list[str]:
    cmd = ["ffmpeg", "-v", "error", "-nostdin", "-i", str(src)]
    for _, srt in subs:
        cmd += ["-sub_charenc", "UTF-8", "-i", str(srt)]
    cmd += ["-map", "0"]
    for i in range(len(subs)):
        cmd += ["-map", str(i + 1)]
    cmd += ["-c", "copy", "-c:s", "mov_text", "-disposition:s", "0"]
    for i, (lang, _) in enumerate(subs):
        k = existing_subs + i
        cmd += [f"-metadata:s:s:{k}", f"language={lang.alpha3}",  # MP4 takes ISO 639-2/T
                f"-metadata:s:s:{k}", f"title={track_title(lang)}"]
    cmd += ["-disposition:s:" + str(existing_subs), "default", str(out)]
    return cmd


def embed(movie: Path, subs: list[tuple[Language, Path]]) -> bool:
    """Mux the subtitles into the movie in place. False leaves everything as it was."""
    # Rewrite the real file, so a symlink to it keeps working.
    target = movie.resolve()
    ext = target.suffix.lower()
    if ext not in MKV_EXTS | FFMPEG_EXTS:
        eprint(f"  cannot embed subtitles in a {ext} file; keeping them beside it.")
        return False
    if ext in MKV_EXTS and not shutil.which("mkvmerge"):
        eprint("  mkvmerge not found (sudo dnf install mkvtoolnix); keeping the subtitles beside it.")
        return False

    size = target.stat().st_size
    free = shutil.disk_usage(target.parent).free
    if free < size + SPACE_MARGIN:
        eprint(f"  not enough free space to rewrite the movie ({free / 2**30:.1f} GiB free, "
               f"{(size + SPACE_MARGIN) / 2**30:.1f} GiB needed); keeping the subtitles beside it.")
        return False

    before = probe(target)
    tmp = target.with_name(f".{target.stem}.embedding{target.suffix}")
    names = ", ".join(str(lang) for lang, _ in subs)
    eprint(f"\n> embedding {names} into {target.name} ({size / 2**30:.1f} GiB, nothing re-encoded)...")
    try:
        dropped = 0
        if ext in MKV_EXTS:
            cmd, dropped = mkvmerge_cmd(target, tmp, subs)
            if dropped:
                eprint(f"  replacing {dropped} OCR subtitle track(s) of the same language")
            proc = subprocess.run(cmd, capture_output=True, text=True)
            failed = proc.returncode >= 2  # 1 = warnings only
        else:
            proc = subprocess.run(ffmpeg_cmd(target, tmp, subs, len(before["subs"])),
                                  capture_output=True, text=True)
            failed = proc.returncode != 0
        if failed:
            eprint(f"  muxing failed: {(proc.stdout + proc.stderr).strip()[-500:]}")
            return False

        after = probe(tmp)
        problems = []
        expected = len(before["subs"]) + len(subs) - dropped
        if len(after["subs"]) != expected:
            problems.append(f"{len(after['subs'])} subtitle tracks, expected {expected}")
        if abs(after["duration"] - before["duration"]) > 1:
            problems.append(f"duration {after['duration']:.1f}s, was {before['duration']:.1f}s")
        if len(after["audio"]) != len(before["audio"]):
            problems.append(f"{len(after['audio'])} audio tracks, was {len(before['audio'])}")
        if len(after["video"]) != len(before["video"]):
            problems.append(f"{len(after['video'])} video tracks, was {len(before['video'])}")
        # Muxers pack differently, so a few % either way is normal; a truncated
        # file is caught by the duration check, this only catches lost streams.
        if tmp.stat().st_size < size * 0.9:
            problems.append(f"the new file is {tmp.stat().st_size / size:.0%} of the original's size")
        if problems:
            eprint("  the new file does not check out (" + "; ".join(problems) +
                   "); the original was not touched.")
            return False

        shutil.copymode(target, tmp)
        os.replace(tmp, target)
    finally:
        tmp.unlink(missing_ok=True)
    eprint(f"  done: {len(after['subs'])} subtitle track(s) in {target.name}")
    return True


def finish(job: Job, pool: ProviderPool, opts) -> bool:
    """Download, sync and embed what was found for one video."""
    movie, ok = job.movie, True
    langs = [lang for lang, candidates in job.found.items() if candidates]
    if not langs:
        return True
    if not movie.is_file():
        raise Fail(f"not a file: {movie}")
    ready: list[tuple[Language, Path]] = []
    with tempfile.TemporaryDirectory(prefix="fetch-subtitle-ref-") as refdir:
        reference, voices = disc_reference(movie, Path(refdir)), None
        if reference is None:
            reference = extract_audio(movie, Path(refdir))
            voices = voice_starts(reference)
        for lang in langs:
            local = all(isinstance(c.sub, FolderSubtitle) for c in job.found[lang])
            eprint(f"\n> [{lang}] {'using the local subtitle' if local else 'downloading'}...")
            lang_ok, srt = fetch(job, pool, lang, opts, reference, voices)
            ok &= lang_ok
            if srt:
                ready.append((lang, srt))
    # All languages in one pass: rewriting a 50 GB remux once is enough.
    if ready and opts.embed and embed(movie, ready):
        for _, srt in ready:
            srt.unlink()  # now inside the movie; a copy beside it would show twice
        print(movie)  # stdout: what was written, for piping
    else:
        for _, srt in ready:
            print(srt)
    return ok


# ---------------------------------------------------------------------- main

def parse_partial_match(text: str) -> float:
    try:
        value = float(text)
    except ValueError:
        value = -1.0
    if value == 0:
        return DEFAULT_PARTIAL_MATCH
    if not 0.1 <= value <= 1:
        raise argparse.ArgumentTypeError(
            f"{text!r} is not 0 (default, {DEFAULT_PARTIAL_MATCH}) or a number from 0.1 to 1")
    return value


def opensubtitles_credentials() -> tuple[str, str] | None:
    user = os.environ.get("OPENSUBTITLES_USERNAME")
    password = os.environ.get("OPENSUBTITLES_PASSWORD")
    if user and password:
        return user, password
    if CREDENTIALS_FILE.is_file():
        conf = {}
        for line in CREDENTIALS_FILE.read_text().splitlines():
            key, sep, value = line.partition("=")
            if sep and not line.lstrip().startswith("#"):
                conf[key.strip().lower()] = value.strip()
        if conf.get("username") and conf.get("password"):
            return conf["username"], conf["password"]
    return None


def parse_language(code: str) -> Language:
    try:
        return Language.fromietf(code)
    except ValueError:
        raise argparse.ArgumentTypeError(f"unknown language code: {code!r} (use e.g. pt-BR, pt, en, es)")


def expand_movies(paths: list[Path]) -> list[tuple[Path, Path | None]]:
    """Replaces each folder with the videos inside it, searched recursively.

    Each video comes with the folder it was found under, None if named directly.

    Hidden files are skipped: they include the .<name>.embedding.<ext> copy an
    interrupted run may leave behind.
    """
    movies: list[tuple[Path, Path | None]] = []
    for path in paths:
        # absolute(), not resolve(): a symlinked movie gets its subtitle next to
        # the link the user passed, not next to the link target. normpath: "."
        # and ".." have no name to search by.
        path = path.expanduser().absolute()
        if not path.is_dir():
            movies.append((path, None))
            continue
        path = Path(os.path.normpath(path))
        found = sorted(p for p in path.rglob("*")
                       if p.suffix.lower() in VIDEO_EXTS and not p.name.startswith(".")
                       and p.is_file())
        if not found:
            eprint(f"no video files in {path}")
        movies.extend((p, path) for p in found)
    return movies


def argument_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="fetch-subtitle.sh",
        usage="%(prog)s [options] MOVIE_OR_FOLDER...",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        add_help=False,
        description=f"""\
Finds a subtitle for a movie or episode online, corrects its timing to match
the video, and puts it inside the video file as a track you can select.

With no options, for each video it:
  1. skips it if it already has a subtitle in the language ({DEFAULT_LANGUAGE} unless
     you choose another; any Portuguese track inside the video counts);
  2. searches online and downloads the best match;
  3. fixes the timing, or tries the next match if it cannot;
  4. adds the subtitle to the video file, without re-encoding.
MKV, MP4, M4V and MOV files can hold the subtitle. For other formats it is
saved beside the video, as <movie>.<lang>.srt.""",
        epilog=f"""\
Examples:
  Brazilian Portuguese subtitle for one movie:
    fetch-subtitle.sh Dune.mkv
  English and Brazilian Portuguese, for every video in a folder:
    fetch-subtitle.sh -l en -l pt-BR ~/Videos/Dark
  Do not change the video, only save the .srt beside it:
    fetch-subtitle.sh --no-embed Dune.mkv
  Use the files in the "Subs" folder that came with the video first:
    fetch-subtitle.sh -s Subs ~/Videos/Dark
  Wrong subtitles for a series? Choose the doubtful ones yourself:
    fetch-subtitle.sh -m 0 ~/Videos/Dark

OpenSubtitles.com account:
  The biggest source, skipped unless you have a (free) account there. Put it in
  {CREDENTIALS_FILE} (chmod 600):
    username = me
    password = secret
  or set OPENSUBTITLES_USERNAME and OPENSUBTITLES_PASSWORD.""",
    )
    ap.add_argument("movie", type=Path, nargs="+", metavar="MOVIE_OR_FOLDER",
                    help="one or more videos or folders. A folder is searched for videos, "
                         "subfolders too, and the folder names help identify them")

    what = ap.add_argument_group("What to fetch")
    what.add_argument("-l", "--language", type=parse_language, action="append", dest="languages",
                      metavar="CODE",
                      help=f"subtitle language: pt-BR, pt, en, es... Repeat it for several; "
                           f"the first is the one shown by default (default: {DEFAULT_LANGUAGE})")
    what.add_argument("-f", "--force", action="store_true",
                      help="fetch even if there is already a subtitle in that language. One inside "
                           "the video is kept and the new one added; a <movie>.<lang>.srt beside "
                           "it is replaced")

    where = ap.add_argument_group("Where to look")
    where.add_argument("-s", "--subs-folder", metavar="NAME",
                       help="first use subtitle files you already have, in a folder with this name "
                            "(such as Subs) beside the video or above it. Only languages missing "
                            "there are searched online")
    where.add_argument("-p", "--provider", action="append", dest="providers", metavar="SITE",
                       help=f"search only this site. Repeat it for several "
                            f"(default: {', '.join(DEFAULT_PROVIDERS)})")

    choosing = ap.add_argument_group("Choosing the subtitle")
    choosing.add_argument("-m", "--partial-match", type=parse_partial_match, metavar="N",
                          help=f"ask you when a subtitle may be for something else: its title is "
                               f"less similar to the video's than N, or the site lists it under "
                               f"another episode. N goes from 0.1 (rarely ask) to 1 (ask unless "
                               f"identical); 0 means the usual {DEFAULT_PARTIAL_MATCH}. The "
                               f"questions come at the end, with previews. Without -m it never asks")
    choosing.add_argument("-n", "--tries", type=int, default=3, metavar="COUNT",
                          help="how many subtitles to download and try per language before giving "
                               "up (default: %(default)s)")

    timing = ap.add_argument_group("Timing")
    timing.add_argument("-t", "--tolerance", type=float, default=TOLERANCE, metavar="SECONDS",
                        help="leave the timing as it is when it is off by less than this; "
                             "otherwise correct it (default: %(default)s)")
    timing.add_argument("--keep-unsynced", action="store_true",
                        help="if the timing of none can be corrected, save the best match anyway, "
                             "beside the video. Normally nothing is saved")

    output = ap.add_argument_group("Output")
    output.add_argument("--no-embed", dest="embed", action="store_false",
                        help="do not change the video; save the subtitle beside it as "
                             "<movie>.<lang>.srt, which most players load by themselves")
    output.add_argument("-v", "--verbose", action="store_true",
                        help="show more messages, such as why a site failed")
    output.add_argument("-h", "--help", action="help", help="show this help")
    return ap


def main() -> int:
    ap = argument_parser()
    if len(sys.argv) == 1:
        ap.print_help(sys.stderr)
        return 2
    opts = ap.parse_args()
    languages = opts.languages or [Language.fromietf(DEFAULT_LANGUAGE)]
    movies = expand_movies(opts.movie)
    if not movies:
        eprint("error: nothing to process")
        return 1

    # Unreachable providers are expected and skipped; their tracebacks are noise.
    logging.basicConfig(level=logging.INFO if opts.verbose else logging.CRITICAL,
                        format="    %(name)s: %(message)s")

    CACHE_FILE.parent.mkdir(parents=True, exist_ok=True)
    region.configure("dogpile.cache.dbm", expiration_time=timedelta(days=30),
                     arguments={"filename": str(CACHE_FILE)})

    # A title search for a popular movie can run to 20+ pages; the best matches
    # (hash, IMDb id) come first anyway.
    provider_configs = {"opensubtitlescom": {"max_result_pages": 3}}
    providers = opts.providers or DEFAULT_PROVIDERS
    creds = opensubtitles_credentials()
    if creds:
        provider_configs["opensubtitlescom"].update(username=creds[0], password=creds[1])
    elif "opensubtitlescom" in providers:
        eprint("warning: no OpenSubtitles.com account configured; it can search but not\n"
               "         download. Create a free one at opensubtitles.com and put it in\n"
               f"         {CREDENTIALS_FILE} (see --help).")
        providers = [p for p in providers if p != "opensubtitlescom"]

    # Nobody to ask (cron, a pipe): the doubtful are handled as they come.
    can_ask = opts.partial_match is not None and sys.stdin.isatty()
    if opts.partial_match is not None and not can_ask:
        eprint("warning: no terminal to ask in; doubtful subtitles are saved beside the video.")

    ok = True
    waiting: list[Job] = []
    with ProviderPool(providers=providers,
                      provider_configs=provider_configs) as pool:
        for movie, root in movies:
            eprint(f"\n== {movie.name}")
            try:
                if not movie.is_file():
                    raise Fail(f"not a file: {movie}")
                embedded = check_movie(movie, languages)
                video, titles = identify(movie, root)
                others = other_episodes(movie, [m for m, r in movies if r == root]) if root else set()
                job = Job(movie, video)
                for lang in languages:
                    if not wanted(movie, lang, opts, embedded):
                        continue
                    found = []
                    if opts.subs_folder:
                        eprint(f"\n> [{lang}] looking in {opts.subs_folder}...")
                        found = from_folder(movie, video, root, opts.subs_folder, lang,
                                            only_video=len(movies) == 1)
                    if not found:
                        found = search(movie, video, titles, pool, lang, others,
                                       opts.partial_match)
                    if found:
                        job.found[lang] = found
                    else:
                        ok = False
                if can_ask and job.doubtful():
                    # The whole video waits, its other languages too, so it is
                    # rewritten only once.
                    eprint("  in doubt; asking at the end.")
                    waiting.append(job)
                    continue
                ok &= finish(job, pool, opts)
            except (Fail, ValueError) as exc:
                eprint(f"  error: {exc}")
                ok = False

        if waiting:
            ask_all(waiting, pool)
        for job in waiting:
            ok &= all(job.found.values())  # a skipped one is still missing
            if not any(job.found.values()):
                continue
            eprint(f"\n== {job.movie.name}")
            try:
                ok &= finish(job, pool, opts)
            except (Fail, ValueError) as exc:
                eprint(f"  error: {exc}")
                ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
