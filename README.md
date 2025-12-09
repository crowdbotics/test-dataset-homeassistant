# Open Home Foundation Ecosystem - Enterprise Test Dataset

A comprehensive collection of the **Open Home Foundation (OHF)** ecosystem repositories, assembled as an enterprise-like test codebase for research, tooling development, and understanding complex multi-repo software systems.

## Why This Dataset?

Finding an OSS codebase that resembles a real enterprise application is challenging. Most open source projects are:
- Single repos with one primary language
- Artificially organized for educational purposes
- Too small to represent enterprise complexity

The **Open Home Foundation ecosystem** is different:

- **Real enterprise patterns**: Multiple teams, different tech stacks, organic growth over 10+ years
- **Not artificially complex**: Grew into complexity naturally like real companies do
- **Multiple layers**: OS → Supervisor → Core → Frontend → Integrations → Add-ons
- **Active development**: Still rapidly evolving, not ossified

This mirrors the complexity found in enterprises like Workday, Salesforce, banks, and insurance companies.

## Quick Stats

| Metric | Value |
|--------|-------|
| **Total Repositories** | 69 |
| **Total Lines of Code** | **6.7 million** |
| **Total Files** | 55,897 |
| **Languages** | 60+ |

## Clone Script

To reproduce this dataset:

```bash
./clone-ecosystem.sh
```

The script clones repositories with `--depth 1` for efficiency (~320MB total).

## About the Open Home Foundation

The [Open Home Foundation](https://www.openhomefoundation.org/) is a non-profit organization that owns and governs over **250 open source projects, standards, drivers, and libraries**. It was created to ensure smart home technology remains open, private, and sustainable.

## License

Each repository retains its original license. Most are Apache 2.0 or MIT. See individual repos for details.

---

*Generated: December 2025*
