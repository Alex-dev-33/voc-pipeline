import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs
from google_play_scraper import Sort, reviews

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path != '/reviews':
            self.send_response(404)
            self.end_headers()
            return

        qs = parse_qs(parsed.query)
        count = int(qs.get('count', [20])[0])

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

        body = json.dumps(cleaned, ensure_ascii=False).encode('utf-8')
        self.send_response(200)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.end_headers()
        self.wfile.write(body)

print('Scraper API running on http://localhost:8787/reviews?count=20')
HTTPServer(('127.0.0.1', 8787), Handler).serve_forever()