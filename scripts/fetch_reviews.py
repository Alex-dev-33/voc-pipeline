import json
import sys
from google_play_scraper import Sort, reviews

# Фикс кодировки вывода на Windows, чтобы n8n не ломал кириллицу
sys.stdout.reconfigure(encoding='utf-8')

count = int(sys.argv[1]) if len(sys.argv) > 1 else 50

result, _ = reviews(
    'ru.aviasales',
    lang='ru',
    country='ru',
    sort=Sort.NEWEST,
    count=count
)

cleaned = [
    {
        'review_id': r['reviewId'],
        'rating': r['score'],
        'app_version': r.get('reviewCreatedVersion'),
        'created_at': r['at'].isoformat() if r.get('at') else None,
        'content': (r.get('content') or '').strip(),
        'thumbs_up': r.get('thumbsUpCount', 0)
    }
    for r in result
]

print(json.dumps(cleaned, ensure_ascii=False))