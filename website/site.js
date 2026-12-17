const clock = document.getElementById('clock');

function updateClock() {
    const now = new Date();
    clock.textContent = new Intl.DateTimeFormat('en-GB', {
        hour: '2-digit',
        minute: '2-digit',
        second: '2-digit',
        hour12: false
    }).format(now);
}

updateClock();
setInterval(updateClock, 1000);

const navLinks = [...document.querySelectorAll('.main-nav a')];

navLinks.forEach((link) => {
    link.addEventListener('click', () => {
        navLinks.forEach((item) => item.classList.remove('active'));
        link.classList.add('active');
    });
});
