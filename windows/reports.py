"""Projects and reports, by the same rules as WaktuKu on the Mac."""

import unicodedata
import uuid
from collections import defaultdict
from datetime import date, datetime, timedelta

MAX_DAYS = 3700


def fold(text: str) -> str:
    """Without case and accents."""
    return "".join(c for c in unicodedata.normalize("NFKD", text.casefold()) if not unicodedata.combining(c))


def matches(keyword: str, text: str) -> bool:
    """Finds words that start with the keyword. Up to 3 characters have to be a whole word. Both have to be folded."""
    if not keyword:
        return False
    start = text.find(keyword)
    while start >= 0:
        end = start + len(keyword)
        starts_word = not keyword[0].isalnum() or start == 0 or not text[start - 1].isalnum()
        ends_word = len(keyword) > 3 or not keyword[-1].isalnum() or end == len(text) or not text[end].isalnum()
        if starts_word and ends_word:
            return True
        start = text.find(keyword, start + 1)
    return False


def in_tree_order(projects: list) -> list:
    """Each project directly followed by those inside it. Parents that don't exist or make a circle are removed."""
    ids = {project["id"] for project in projects}
    children = defaultdict(list)
    for project in projects:
        children[project["parentID"] if project["parentID"] in ids else None].append(project)
    visited, result = set(), []

    def add(project, parent):
        if project["id"] in visited:
            return
        visited.add(project["id"])
        result.append({**project, "parentID": parent})
        for child in children[project["id"]]:
            add(child, project["id"])

    for project in children[None]:
        add(project, None)
    for project in projects:  # Only circles are left.
        add(project, None)
    return result


def clean_projects(value) -> list:
    """Checks a list of projects from the dashboard. Raises ValueError."""

    def strings(items, limit):
        if not isinstance(items, list) or len(items) > 1000 or not all(isinstance(item, str) for item in items):
            raise ValueError("Invalid list.")
        return list(dict.fromkeys(item.strip()[:limit] for item in items if item.strip()))

    if not isinstance(value, list) or len(value) > 500 or not all(isinstance(item, dict) for item in value):
        raise ValueError("Invalid projects.")
    projects, ids, used_apps = [], set(), set()
    for item in value:
        name, rating = item.get("name"), item.get("productivity", 0)
        if not isinstance(name, str) or not name.strip():
            raise ValueError("Every project needs a name.")
        if isinstance(rating, bool) or not isinstance(rating, (int, float)) or not -1 <= rating <= 1:
            raise ValueError("Invalid productivity.")
        try:
            identifier = str(uuid.UUID(item["id"])).upper()
            parent = str(uuid.UUID(item["parentID"])).upper() if item.get("parentID") else None
        except (KeyError, TypeError, ValueError, AttributeError):
            raise ValueError("Invalid project.") from None
        if identifier in ids:
            raise ValueError("Two projects have the same ID.")
        ids.add(identifier)
        # An app is in one project at most.
        apps = [app for app in strings(item.get("apps", []), 300) if app not in used_apps]
        used_apps.update(apps)
        projects.append({
            "id": identifier, "name": name.strip()[:200], "keywords": strings(item.get("keywords", []), 200),
            "apps": apps, "parentID": parent, "productivity": rating,
        })
    return in_tree_order(projects)


class Classifier:
    """The first project with a matching keyword wins, unless a project inside it matches too. Without a matching
    keyword, it is the project the app is assigned to."""

    def __init__(self, projects: list):
        self.keywords = [[fold(keyword) for keyword in project["keywords"]] for project in projects]
        positions = {project["id"]: index for index, project in enumerate(projects)}
        self.children = defaultdict(list)
        self.owners = {}
        for index, project in enumerate(projects):
            if project["parentID"] in positions:
                self.children[positions[project["parentID"]]].append(index)
            for app in project["apps"]:
                self.owners.setdefault(app, index)

    def position(self, app_id: str, app_name: str, title: str):
        """The project's place in the list, or None for unassigned time."""
        text = fold(app_name + "\n" + title)

        def first(indexes):
            return next((i for i in indexes if any(matches(keyword, text) for keyword in self.keywords[i])), None)

        found = first(range(len(self.keywords)))
        inside = found
        while inside is not None:
            found = inside
            inside = first(self.children[found])
        return self.owners.get(app_id) if found is None else found


def midnight(day: date) -> float:
    return datetime(day.year, day.month, day.day).timestamp()


def bucket_start(day: date, unit: str) -> date:
    if unit == "week":
        return day - timedelta(days=day.weekday())
    return day.replace(day=1) if unit == "month" else day


def report(store, projects: list, first: date, last: date, search: str = "", now: float = None) -> dict:
    """Where time went from the first to the last day, both included."""
    now = datetime.now().timestamp() if now is None else now
    days = (last - first).days + 1
    if not 1 <= days <= MAX_DAYS or first.year < 2000 or last.year > 2100:
        raise ValueError("Choose other dates.")
    unit = "hour" if days == 1 else "day" if days <= 31 else "week" if days <= 183 else "month"
    recording_since = store.first_start()

    slots, buckets, previous = [], [], None
    days_begun, weekdays_begun = 0, [0] * 7
    for offset in range(days):
        day = first + timedelta(days=offset)
        start, end = midnight(day), midnight(day + timedelta(days=1))
        # Days before the first recording would make every average too low.
        if start <= now and recording_since is not None and end > recording_since:
            days_begun += 1
            weekdays_begun[day.weekday()] += 1
        # Not every day has 24 hours.
        while start < end:
            hour = datetime.fromtimestamp(start).hour
            key = start if unit == "hour" else bucket_start(day, unit)
            if key != previous:
                previous = key
                buckets.append({"date": day.isoformat(), "hour": hour, "seconds": defaultdict(float)})
            buckets[-1]["until"] = day.isoformat()
            slots.append((start, min(start + 3600, end), hour, day.weekday(), buckets[-1]["seconds"]))
            start += 3600

    projects = in_tree_order(projects)
    classifier = Classifier(projects)
    parents = {project["id"]: project["parentID"] for project in projects}

    def group(project) -> str:
        """The outermost project itself, or the one directly inside it."""
        path = [project["id"]]
        while parents[path[0]]:
            path.insert(0, parents[path[0]])
        return path[:2][-1]

    groups = [group(project) for project in projects]
    words = fold(search).split()
    known, names = {}, {}
    usages = defaultdict(float)
    hours, weekdays = [0.0] * 24, [0.0] * 7
    total = balance = 0.0
    first_slot = 0
    range_start, range_end = slots[0][0], slots[-1][1]
    # Oldest first, so the search for the first hour never has to go back.
    for start, end, app_id, app_name, title in store.rows(range_start, range_end):
        key = (app_id, app_name, title)
        if key not in known:
            position = classifier.position(*key)
            text = fold("\n".join([*key[1:], projects[position]["name"] if position is not None else ""]))
            known[key] = (all(word in text for word in words), position)
        found, position = known[key]
        if not found:
            continue
        start, end = max(start, range_start), min(end, range_end)
        names[app_id] = app_name
        usages[app_id, title, position] += end - start
        total += end - start
        if position is not None:
            balance += (end - start) * projects[position]["productivity"]
        while slots[first_slot][1] <= start:
            first_slot += 1
        index = first_slot
        while index < len(slots) and slots[index][0] < end:
            slot_start, slot_end, hour, weekday, seconds = slots[index]
            part = min(end, slot_end) - max(start, slot_start)
            hours[hour] += part
            weekdays[weekday] += part
            seconds[groups[position] if position is not None else ""] += part
            index += 1

    apps = {app_id: {"id": app_id, "name": name, "seconds": 0.0, "usages": []} for app_id, name in names.items()}
    own = {index: {"seconds": 0.0, "usages": []} for index in [*range(len(projects)), None]}
    for (app_id, title, position), seconds in sorted(usages.items(), key=lambda item: -item[1]):
        project = projects[position]["name"] if position is not None else None
        for target, usage in [
            (apps[app_id], {"title": title, "project": project, "seconds": seconds}),
            (own[position], {"title": title, "app": names[app_id], "seconds": seconds}),
        ]:
            target["seconds"] += seconds
            if len(target["usages"]) < 50:
                target["usages"].append(usage)

    def longest_first(items) -> list:
        return sorted(items, key=lambda item: (-item["seconds"], item["name"]))

    def nodes(parent) -> list:
        result = []
        for index, project in enumerate(projects):
            if project["parentID"] != parent:
                continue
            children = nodes(project["id"])
            seconds = own[index]["seconds"] + sum(child["seconds"] for child in children)
            if seconds > 0:
                result.append({
                    "id": project["id"], "name": project["name"], "seconds": seconds,
                    "usages": own[index]["usages"], "children": children,
                })
        return longest_first(result)

    tree = nodes(None)
    if own[None]["seconds"] > 0:
        tree.append({"id": "", "name": "Unassigned", "children": [], **own[None]})
    group_seconds = defaultdict(float)
    for bucket in buckets:
        for identifier, seconds in bucket["seconds"].items():
            group_seconds[identifier] += seconds
    project_names = {project["id"]: project["name"] for project in projects}
    is_rated = any(project["productivity"] for project in projects)
    return {
        "unit": unit, "days": days, "total": total, "dailyAverage": total / max(1, days_begun),
        # From 0 to 1, where 0.5 is neutral. Unassigned time is neutral.
        "productivity": (balance / total + 1) / 2 if total and is_rated else None,
        "since": date.fromtimestamp(recording_since).isoformat() if recording_since is not None else None,
        "hours": [seconds / max(1, days_begun) for seconds in hours],
        "weekdays": [seconds / max(1, count) for seconds, count in zip(weekdays, weekdays_begun)],
        "buckets": buckets,
        "groups": longest_first(
            {"id": identifier, "name": project_names[identifier], "seconds": seconds}
            for identifier, seconds in group_seconds.items() if identifier
        ),
        "projects": tree, "apps": longest_first(apps.values()),
    }
