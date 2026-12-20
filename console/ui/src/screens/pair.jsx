import Pair from '../pages/Pair.jsx';

// #/pair?code=<code>: the one-time link `factory console pair` prints.
function PairBrowser({ query }) {
    return <Pair code={query.code || null} />;
}

export const route = { name: 'pair', pattern: '/pair', component: PairBrowser };
